import Foundation
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case account, server, secrets, general, appearance, reader, slides, docs, personalization, voice, notifications, quickAsk, models,
         prompts, skills, tools, functions, integrations, subagents, authoring, archived, data
    var id: Self { self }
}

/// App-wide state: the connection to Open WebUI, the signed-in user and the lists in the sidebar.
@Observable
final class AppModel {
    /// `offline`: the saved session couldn't be checked (no network, server down); the token is kept and the launch can be retried.
    enum Phase: Equatable { case starting, signedOut, signedIn, offline }

    /// What a failed session check at launch means: only a 401 ends the session (and drops the token);
    /// anything else, a 403 from a proxy in front of the server included, keeps the token to retry later.
    static func launchFailure(status: Int?) -> (phase: Phase, deleteToken: Bool) {
        status == 401 ? (.signedOut, true) : (.offline, false)
    }

    /// What to say when the server refuses an API key as a sign-in, nil for any other failure. Open WebUI
    /// 0.14 answers the session check with 403 "A human session is required." for a key, and its socket
    /// takes only a session's token, so a key can't sign a person in there.
    static func apiKeyRefusal(status: Int?, message: String?) -> String? {
        guard status == 403, message?.localizedCaseInsensitiveContains("human session") == true else { return nil }
        return "This server doesn't take an API key as a sign-in (Open WebUI 0.14 and later need your own session). Sign in with your account instead."
    }

    /// The setting that keeps this device signed out of a server whose session it still shares.
    static func signedOutKey(_ url: URL) -> String { "signedOut." + url.absoluteString }

    /// How Log out ends the session. One shared through iCloud Keychain is the other devices' too, so
    /// this device only leaves it (the token stays, and the server isn't told, which would revoke it for
    /// all of them); a session that's this device's alone is deleted and revoked. Everywhere always is.
    static func signOutKeepsSession(shared: Bool, everywhere: Bool) -> Bool { shared && !everywhere }

    /// Whether the Keychain's session is another one than the one the server rejected: the sign-in is shared
    /// with the person's other devices through iCloud Keychain, so a newer one saved there (another device
    /// signed in again) stays, and is used, instead of being deleted with the rejected one.
    static func storedSessionIsNewer(rejected: String?, stored: String?) -> Bool {
        guard let stored else { return false }
        return stored != rejected
    }

    /// Whether a delete's failure means the chat is already gone: Open WebUI answers 404 for a chat it doesn't have.
    static func chatAlreadyGone(status: Int?) -> Bool { status == 404 }

    /// Whether a `/api/v1/auths/sessions` failure means the server doesn't offer renewable native sessions.
    static func sessionUpgradeShouldDegrade(status: Int?) -> Bool {
        status.map { [403, 404, 405, 501].contains($0) } ?? false
    }

    /// A 401 from `sender` ends the session only when it came from the session in use.
    static func unauthorizedEndsSession(sender: ObjectIdentifier?, current: ObjectIdentifier?, phase: Phase) -> Bool {
        phase == .signedIn && sender != nil && sender == current
    }

    // Connection
    var serverURLString: String {
        didSet { UserDefaults.standard.set(serverURLString, forKey: "serverURL") }
    }
    private(set) var phase: Phase = .starting
    private(set) var user: SessionUser?
    private(set) var config: ServerConfig?
    private(set) var api: APIClient?
    let socket = SocketClient()

    // Content
    private(set) var models: [AIModel] = []
    private(set) var chats: [ChatSummary] = []
    private(set) var pinned: [ChatSummary] = []
    /// Open WebUI's folders, flat; the sidebar builds the tree. Their chats aren't in `chats`.
    private(set) var folders: [ChatFolder] = []
    /// Folders shared with this person that are open here.
    @ObservationIgnored private var sharedFoldersOpen: Set<String> = []
    /// Whether the server lets this account use folders (Admin › Settings and the user's permissions).
    private(set) var foldersAvailable = false
    /// Each open folder's own chats, by folder id; a closed folder's load when it opens.
    private(set) var folderChats: [String: [ChatSummary]] = [:]
    /// The Chats section's list when its menu asks for archived or all chats, or by creation date;
    /// nil when it shows `chats` (active, by last activity).
    private(set) var customChats: [ChatSummary]?
    /// What the sidebar's Chats section lists.
    var sidebarChats: [ChatSummary] { customChats ?? chats }
    /// The newest chats wherever they are (folders and Pinned included), latest first: what Search,
    /// Quick Ask and the new chat's Recents offer. nil until loaded (or when the load failed).
    private var loadedRecentChats: [ChatSummary]?
    var recentChats: [ChatSummary] {
        if let loadedRecentChats { return loadedRecentChats }
        return Self.mergedRecents([pinned, chats] + folderChats.values.map { $0 })
    }

    /// Lists merged without repeats, latest activity first.
    static func mergedRecents(_ lists: [[ChatSummary]]) -> [ChatSummary] {
        var seen = Set<String>()
        return lists.joined().filter { seen.insert($0.id).inserted }.sorted { $0.updatedAt > $1.updatedAt }
    }
    /// The Chats section's ⋯ menu: which chats, and by which date they're ordered and grouped.
    var chatListStatus: ChatListStatus = ChatListStatus(rawValue: UserDefaults.standard.string(forKey: "sidebar.chats.status") ?? "") ?? .active {
        didSet {
            guard chatListStatus != oldValue else { return }
            UserDefaults.standard.set(chatListStatus.rawValue, forKey: "sidebar.chats.status")
            Task { await reloadChats() }
        }
    }
    /// Reads made here that the loaded lists don't show yet (seconds), by chat id.
    private(set) var readMarks: [String: Int] = [:]
    private(set) var knowledge: [KnowledgeBase] = []
    /// Plugins (tools, tool servers, MCP servers) and Open Terminal machines the user can turn on per chat.
    private(set) var tools: [ToolItem] = []
    private(set) var machines: [Machine] = []
    /// Whether each machine answered when last checked, by id; the machine picker shows it.
    private(set) var machineStatus: [String: MachineStatus] = [:]
    @ObservationIgnored private var machinesChecked: Date?
    /// Whether this server lets chats use machines at all (Open WebUI's tool servers switch).
    var machinesAvailable: Bool { config?.feature("enable_tool_servers") != false }
    /// Tools with settings each person can change (UserValves), for the gear in the tools panel.
    private(set) var userValveTools: Set<String> = []
    /// Prompts saved in Workspace › Prompts, the composer's slash commands; loaded when the picker first opens.
    private(set) var prompts: [PromptCommand] = []
    /// Skills from Workspace › Skills, for `$` mentions, the `/` list and the + menu; loaded with the prompts.
    private(set) var skills: [SkillItem] = []
    /// Whether the first load of the prompts and of the skills has ended (either way), so an empty
    /// picker can tell "Loading…" from "nothing there".
    private(set) var promptsReady = false
    private(set) var skillsReady = false
    var commandsReady: Bool { promptsReady && skillsReady }
    /// Toasts from plugins (`notification` events), newest last; each goes away by itself.
    private(set) var notices: [PluginNotice] = []
    /// Older servers may omit this flag. Keep the interpreter available unless explicitly disabled.
    var codeInterpreterAvailable: Bool { config?.features?["enable_code_interpreter"]?.bool ?? true }
    var webSearchAvailable: Bool { config?.feature("enable_web_search") ?? false }
    /// Admin Settings › Images › Image Generation (the server checks the person's permission when asked).
    var imageGenerationAvailable: Bool { config?.feature("enable_image_generation") ?? false }
    /// A cancelled request (a view went away, or a newer load replaced it) is not an error worth showing.
    var lastError: String? {
        didSet { if let lastError, ErrorText.isCancellation(lastError) { self.lastError = nil } }
    }

    /// The documents and slide decks of every chat, for the Library page.
    let library = LibraryStore()
    let automations = AutomationStore()

    // Navigation
    var selection: SidebarItem? = .newChat {
        // A source belongs to the page it was opened from; close it when moving elsewhere.
        didSet {
            guard selection != oldValue else { return }
            // Search opens as a palette over the current page rather than a page of its own.
            if selection == .search { showingSearch = true; selection = oldValue; return }
            // As the web app does, the chat being left and the one opened are both read up to now.
            if case .chat(let left)? = oldValue { markRead(left) }
            if case .chat(let opened)? = selection {
                markRead(opened)
                // Its controller is made now, so the page never makes it while it is being drawn.
                _ = controller(for: opened)
            }
            openSource = nil; openArtifact = nil; openDocument = nil
            openSubAgents = SubAgentPanelState.kept(openSubAgents, selecting: selection)
            if !movingThroughHistory, let oldValue {
                // A new chat that just got its id replaces "New" rather than adding a step.
                let replacesDraft = oldValue == .newChat && selection.map { if case .chat = $0 { true } else { false } } == true && draftJustSaved
                if !replacesDraft { backStack.append(oldValue); if backStack.count > 100 { backStack.removeFirst() } }
                forwardStack.removeAll()
            }
            draftJustSaved = false
            if let savedDraftId, selection != .chat(savedDraftId) { self.savedDraftId = nil }
        }
    }

    /// The new chat on screen that just got its id. On a phone the sidebar's list keeps showing it as
    /// New Chat, so the split view doesn't push the page again mid-reply (which dropped the focus and
    /// what was typed right after the first Send); moving to any other page ends it.
    private(set) var savedDraftId: String?

    // History, as in a browser: back and forward through chats and pages.
    private(set) var backStack: [SidebarItem] = []
    private(set) var forwardStack: [SidebarItem] = []
    private var movingThroughHistory = false
    /// Set when the draft chat gets its id, so the switch to it isn't a history step.
    var draftJustSaved = false
    var canGoBack: Bool { !backStack.isEmpty }
    var canGoForward: Bool { !forwardStack.isEmpty }

    func goBack() {
        guard let target = backStack.popLast() else { return }
        if let selection { forwardStack.append(selection) }
        move(to: target)
    }

    func goForward() {
        guard let target = forwardStack.popLast() else { return }
        if let selection { backStack.append(selection) }
        move(to: target)
    }

    private func move(to target: SidebarItem) {
        movingThroughHistory = true
        selection = target
        movingThroughHistory = false
    }
    /// The chat shown for `.newChat`; replaced after it gets an id.
    private(set) var draft: ChatController!
    /// The new chat beside the New chat page in split view, until its first message saves it.
    var splitDraft: ChatController?
    private var controllers: [String: ChatController] = [:]
    /// The Settings sheet and the pane it opens on.
    var showingSettings = false
    /// The search palette over the window (⌘K, or Search in the sidebar).
    var showingSearch = false
    /// The text in the sidebar's search field.
    var sidebarQuery = ""
    /// A skill or prompt editor open as a palette over the window, as Search is (the Mac; iPhone uses a sheet).
    var workspaceEditor: WorkspaceEditor?
    /// Opens Settings on a workspace pane (Skills or Prompts, from the composer's Manage Skills… and Add Prompts…).
    func openWorkspace(_ filter: PluginsView.Filter) {
        openSettings(filter.pane)
    }
    /// Text to put in the next new chat's composer (from the palette's Compose).
    var pendingComposerText: String?
    /// Files to put back in the new chat's composer with `pendingComposerText` (a first message not sent).
    var pendingComposerAttachments: [Attachment] = []
    var settingsPane = SettingsPane.general
    func openSettings(_ pane: SettingsPane = .general) { settingsPane = pane; showingSettings = true }
    /// The source shown in the right-hand panel (a sheet on iPhone).
    var openSource: SourceSelection? {
        didSet { if openSource != nil { openArtifact = nil; openSubAgents = nil; openDocument = nil; panelCollapsed = false } }
    }
    /// An HTML or SVG artifact previewed in the same panel.
    var openArtifact: Artifact? {
        didSet { if openArtifact != nil { openSource = nil; openSubAgents = nil; openDocument = nil; panelCollapsed = false } }
    }
    /// Sub-agent threads in the same panel: the chat's list, or one thread to read and reply to.
    var openSubAgents: SubAgentPanelState? {
        didSet {
            if openSubAgents != nil { openSource = nil; openArtifact = nil; openDocument = nil; panelCollapsed = false }
            // The panel's chats get their controllers now, so the panel never makes them while it is being drawn.
            if let parent = openSubAgents?.parentChatId { _ = controller(for: parent) }
            if let thread = openSubAgents?.threadId { _ = controller(for: thread) }
            // A chat opened beside the current one is read, as one opened in the main column is.
            if openSubAgents?.isSplit == true, let thread = openSubAgents?.threadId, thread != oldValue?.threadId { markRead(thread) }
            // And on leaving it, as the main column marks the chat it leaves, so updates that came while it was
            // open (its title, follow-ups) don't bring the dot back.
            if oldValue?.isSplit == true, let left = oldValue?.threadId, left != openSubAgents?.threadId { markRead(left) }
            // The split's new chat goes with its pane.
            if openSubAgents?.isNew != true {
                // Its first message still on its way keeps getting its events until the chat has its id.
                if let split = splitDraft, split.isStreaming { sendingDrafts.append(split) }
                splitDraft = nil
            }
        }
    }
    /// A document or slide deck the model wrote in this chat, in the same panel.
    var openDocument: DocumentPanelState? {
        didSet {
            // Another document, or none: the panel goes back beside the page.
            if oldValue?.documentId != openDocument?.documentId { panelExpanded = false }
            guard openDocument != nil else { return }
            if oldValue == nil || oldValue?.documentId != openDocument?.documentId { panelCollapsed = false }
            openSource = nil; openArtifact = nil; openSubAgents = nil
        }
    }
    /// The artifact or source pane is tucked away; it stays open and comes back with one click.
    var panelCollapsed = false
    /// The document fills the window in place of the chat (Full Screen on the Mac), still editable; its button
    /// or Escape puts it back beside the chat.
    var panelExpanded = false
    var hasPanel: Bool { openSource != nil || openArtifact != nil || openSubAgents != nil || openDocument != nil }
    var panelTitle: String {
        if let openArtifact { return openArtifact.title }
        if let openSource { return openSource.citation.title }
        if let openSubAgents { return openSubAgents.isSplit ? (openSubAgents.threadId.flatMap { chatSummary($0)?.title } ?? "Chat") : "Sub-agents" }
        if let openDocument { return openDocument.title }
        return ""
    }
    /// Secrets from the shared 1Password vault.
    let secrets = Secrets()
    /// The chat the person is looking at (an unsaved new chat has none yet).
    var currentChatId: String? {
        if case .chat(let id) = selection { return id }
        return draft?.chatId
    }
    /// Visual customization (accent, fonts, size, width, density).
    let look = Look()

    // Preferences
    var selectedModelId: String {
        didSet { if !standingIn { UserDefaults.standard.set(selectedModelId, forKey: "defaultModel") } }
    }
    /// Set while a model stands in for a default the server doesn't list right now (its connection down), so
    /// the saved default isn't replaced and comes back with it.
    @ObservationIgnored private var standingIn = false
    /// Linda's new-chat defaults are local. Honor a saved Open WebUI choice until changed here.
    private var localWebSearchDefault = UserDefaults.standard.object(forKey: "webSearchDefault") as? Bool {
        didSet { UserDefaults.standard.set(localWebSearchDefault, forKey: "webSearchDefault") }
    }
    var webSearchDefault: Bool {
        get { localWebSearchDefault ?? userSettings.webSearchByDefault ?? true }
        set { localWebSearchDefault = newValue }
    }
    var imageGenerationDefault = UserDefaults.standard.object(forKey: "imageGenerationDefault") as? Bool ?? true {
        didSet { UserDefaults.standard.set(imageGenerationDefault, forKey: "imageGenerationDefault") }
    }
    var codeInterpreterDefault: Bool {
        didSet { UserDefaults.standard.set(codeInterpreterDefault, forKey: "codeInterpreterDefault") }
    }
    /// Context windows set by hand in Settings › Models, by model id; they win over what the server reports.
    var contextWindows: [String: Int] = (UserDefaults.standard.dictionary(forKey: "contextWindows") as? [String: Int]) ?? [:] {
        didSet { UserDefaults.standard.set(contextWindows, forKey: "contextWindows") }
    }
    /// The context window to measure a chat against: the one set in Settings, else the server's.
    func contextWindow(for modelId: String) -> Int? {
        contextWindows[modelId] ?? models.first { $0.id == modelId }?.contextWindow
    }

    var sendWithReturn: Bool {
        didSet { UserDefaults.standard.set(sendWithReturn, forKey: "sendWithReturn") }
    }
    var appearance: String {
        didSet { UserDefaults.standard.set(appearance, forKey: "appearance") }
    }
    /// The person's Open WebUI settings, shared with the web app.
    let userSettings = UserSettings()
    /// The server voice for reading aloud (Settings › Voice); empty is the server's default.
    var voice: String {
        get { userSettings.voice }
        set { userSettings.setVoice(newValue, serverDefault: config?.audio?["tts"]?["voice"]?.string) }
    }
    var autoReadReplies: Bool {
        get { userSettings.responseAutoPlayback }
        set { userSettings.responseAutoPlayback = newValue }
    }
    /// Memory is on when the person turned it on, or by the server's default.
    var memoryEnabled: Bool {
        config?.feature("enable_memories") == true && userSettings.memory(serverDefault: config?.feature("enable_memories") ?? false)
    }

    /// The server the sign-in screen starts with: LINDA_DEFAULT_SERVER in Config/Local.xcconfig, or empty.
    static let defaultServer = Bundle.main.object(forInfoDictionaryKey: "LindaDefaultServer") as? String ?? ""

    init() {
        let d = UserDefaults.standard
        serverURLString = d.string(forKey: "serverURL") ?? Self.defaultServer
        selectedModelId = d.string(forKey: "defaultModel") ?? ""
        codeInterpreterDefault = d.object(forKey: "codeInterpreterDefault") as? Bool ?? true
        sendWithReturn = d.object(forKey: "sendWithReturn") as? Bool ?? true
        appearance = d.string(forKey: "appearance") ?? "system"
        draft = ChatController(app: self)
        userSettings.syncsThemes = true
        ReplyNotifier.shared.install()
        AutomationWatcher.shared.install(self)
        ReplyNotifier.shared.openChat = { [weak self] id in self?.selection = .chat(id) }
        socket.onEvent = { [weak self] event in self?.route(event) }
        socket.onCall = { [weak self] event, reply in self?.routeCall(event, reply: reply) }
        socket.onNamed = { [weak self] name, data in self?.routeNamed(name, data) }
        // Events sent while the socket was down are lost: catch up on the list and streaming replies.
        socket.onReconnect = { [weak self] in self?.resyncStreams(refreshingOpenChat: true) }
        // APIClient posts this for a 401 on a request that carried a token (expired or revoked session).
        unauthorizedObserver = NotificationCenter.default.addObserver(forName: Notification.Name("Linda.unauthorized"), object: nil, queue: .main) { [weak self] note in
            let sender = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated { self?.sessionRejected(by: sender) }
        }
    }
    @ObservationIgnored private var unauthorizedObserver: NSObjectProtocol?
    @ObservationIgnored private var proactiveRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var launchAPI: APIClient?

    private func sessionRejected(by sender: ObjectIdentifier?) {
        guard Self.unauthorizedEndsSession(sender: sender, current: api.map(ObjectIdentifier.init), phase: phase) else { return }
        if api?.isRenewableSession != true {
            let stored = (api?.baseURL ?? serverURL).flatMap { Keychain.load(account: $0.absoluteString) }
            if Self.storedSessionIsNewer(rejected: api?.token, stored: stored) {
                // Another device signed in again since: keep its session and go on with it.
                signOutLocally(deletingSession: false)
                phase = .starting
                Task { await start() }
                return
            }
        }
        signOutLocally()
        lastError = "Your session expired. Sign in again."
    }

    /// Back in the foreground: refresh an expiring renewable session first, then reconnect the socket
    /// and catch up on what was missed.
    func resyncAfterResume() {
        guard phase == .signedIn else { return }
        if let api, api.isRenewableSession {
            Task { [weak self, weak api] in
                guard let self, let api, self.api === api, self.phase == .signedIn else { return }
                do { _ = try await api.refreshIfNeeded() }
                catch let error as APIError where error.status == 401 { return }
                catch {}
                guard self.api === api, self.phase == .signedIn else { return }
                self.socket.reconnectNow()
                self.resyncStreams()
            }
            return
        }
        socket.reconnectNow()
        resyncStreams()
    }

    private func resyncStreams(refreshingOpenChat: Bool = false) {
        guard phase == .signedIn else { return }
        // Events sent while the socket was down are lost, an end among them: the next event marks it again.
        serverActiveChats = []
        Task { await reloadChats() }
        let all: [ChatController] = unsavedChats + Array(controllers.values)
        for controller in all where controller.isStreaming {
            Task { await controller.resync() }
        }
        // The open chat may have changed elsewhere meanwhile (a reply from the web, an edit): read it again.
        // Only after a real reconnect: coming back to the app with the socket up missed nothing.
        if refreshingOpenChat, let open = chatToRefreshAfterReconnect() { Task { await open.load() } }
    }

    /// The chat on screen, when nothing in it streams (a streaming one catches up through resync).
    func chatToRefreshAfterReconnect() -> ChatController? {
        guard case .chat(let id) = selection, let open = controllers[id], !open.isStreaming else { return nil }
        return open
    }

    var serverURL: URL? {
        var text = serverURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        if !text.contains("://") { text = "https://" + text }
        return URL(string: text)
    }

    var colorScheme: ColorScheme? {
        switch appearance {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    /// Light or dark as the theme has it; with no theme, as Settings' Mode does.
    var effectiveColorScheme: ColorScheme? { look.theme?.scheme ?? colorScheme }

    var greeting: String {
        let hour = Calendar.current.component(.hour, from: .now)
        let part = hour < 5 ? "Good evening" : hour < 12 ? "Good morning" : hour < 18 ? "Good afternoon" : "Good evening"
        let first = user?.name.split(separator: " ").first.map(String.init)
        return first.map { "\(part), \($0)" } ?? part
    }

    // MARK: Session

    private func makeRenewableClient(url: URL, session: StoredSession) -> APIClient {
        weak var created: APIClient?
        let client = APIClient(baseURL: url, session: session, onTokenUpdate: { [weak self] updated in
            guard let self, let created, self.api === created else { return }
            self.user?.token = updated.accessToken
            self.socket.updateToken(updated.accessToken)
        })
        created = client
        return client
    }

    /// Clears this device's renewable session and any local legacy token for `url`, preserving an
    /// iCloud-synced legacy token for other devices while keeping this device signed out of it.
    private func forgetRenewableSession(for url: URL) {
        SessionStore.deleteLocal(for: url)
        Keychain.delete(account: url.absoluteString, sync: false)
        if Keychain.isSynced(account: url.absoluteString) {
            UserDefaults.standard.set(true, forKey: Self.signedOutKey(url))
        } else {
            UserDefaults.standard.removeObject(forKey: Self.signedOutKey(url))
        }
    }

    private func scheduleProactiveRefresh(for api: APIClient) {
        proactiveRefreshTask?.cancel(); proactiveRefreshTask = nil
        guard api.isRenewableSession else { return }
        proactiveRefreshTask = Task { @MainActor [weak self, weak api] in
            var minDelay: TimeInterval = 1
            while !Task.isCancelled {
                let delay: TimeInterval? = {
                    guard let self, let api, self.api === api, self.phase == .signedIn,
                          let expiresAt = api.accessExpiresAt else { return nil }
                    return max(minDelay, expiresAt - APIClient.defaultRefreshLeeway - Date().timeIntervalSince1970)
                }()
                guard let delay else { return }
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, let api, self.api === api, self.phase == .signedIn else { return }
                do {
                    _ = try await api.refreshIfNeeded()
                    // Avoid a 1 Hz spin if device clock skew or a short server TTL leaves expiresAt inside leeway.
                    let remaining = (api.accessExpiresAt ?? 0) - APIClient.defaultRefreshLeeway - Date().timeIntervalSince1970
                    minDelay = remaining <= 1 ? 30 : 1
                } catch let error as APIError where error.status == 401 {
                    return
                } catch {
                    minDelay = 30
                }
            }
        }
    }

    /// Restores the saved session. Runs only at launch or to retry an offline launch, so the window's
    /// `.task` running again (a reopened window) leaves a working or signed-out session alone.
    func start() async {
        guard phase == .starting || phase == .offline, !launching else { return }
        launching = true
        defer { launching = false; launchAPI = nil }
        guard let url = serverURL else { phase = .signedOut; return }
        #if DEBUG
        // LINDA_SIGNIN: the sign-in page, without touching the saved session (=verify, enroll or recover
        // opens it at that authenticator step).
        if ProcessInfo.processInfo.environment["LINDA_SIGNIN"] != nil { phase = .signedOut; return }
        #endif
        let candidate: (api: APIClient, deleteOnReject: () -> Void)? = {
            if let local = SessionStore.loadLocal(for: url) {
                return (makeRenewableClient(url: url, session: local), { self.forgetRenewableSession(for: url) })
            }
            if UserDefaults.standard.bool(forKey: Self.signedOutKey(url)), Keychain.load(account: url.absoluteString) != nil {
                return nil
            }
            if let token = Keychain.load(account: url.absoluteString) {
                return (APIClient(baseURL: url, token: token), { Keychain.delete(account: url.absoluteString) })
            }
            return nil
        }()
        if let candidate {
            phase = .starting
            launchAPI = candidate.api
            do {
                var user = try await candidate.api.sessionUser()
                guard phase == .starting, launchAPI === candidate.api else { return }
                user.token = candidate.api.token
                lastError = nil
                await signedIn(api: candidate.api, user: user)
            } catch {
                guard phase == .starting, launchAPI === candidate.api else { return }
                let outcome = Self.launchFailure(status: (error as? APIError)?.status)
                if outcome.deleteToken { candidate.deleteOnReject() } else { lastError = error.localizedDescription }
                phase = outcome.phase
            }
            return
        }
        // Logged out of a shared legacy session, or no saved session: fall back to 1Password API key if configured.
        if UserDefaults.standard.bool(forKey: Self.signedOutKey(url)), Keychain.load(account: url.absoluteString) != nil {
            phase = .signedOut
            return
        }
        guard !secrets.openWebUIKeyRef.isEmpty else { phase = .signedOut; return }
        phase = .starting
        let key: String
        do {
            key = try await secrets.resolve(secrets.openWebUIKeyRef)
        } catch {
            lastError = error.localizedDescription
            phase = .signedOut
            return
        }
        let api = APIClient(baseURL: url, token: key)
        do {
            var user = try await api.sessionUser()
            user.token = key
            await signedIn(api: api, user: user)
        } catch {
            let failure = error as? APIError
            if let refusal = Self.apiKeyRefusal(status: failure?.status, message: failure?.message) {
                lastError = refusal
                phase = .signedOut
                return
            }
            phase = Self.launchFailure(status: failure?.status).phase
        }
    }
    @ObservationIgnored private var launching = false

    /// Retries an offline launch (Retry button, or coming back to the app).
    func retryIfOffline() async {
        guard phase == .offline else { return }
        await start()
    }

    static let pendingMessage = "Your account is waiting for an administrator to approve it."

    /// Signs in with an email and password (or an LDAP user name). Returns the authenticator step the
    /// server asks for first, when it does; nil once signed in.
    func signIn(email: String, password: String, ldap: Bool = false) async throws -> MFAChallenge? {
        guard let url = serverURL else { throw APIError(status: 0, message: "Enter a valid server address.") }
        let step = try await APIClient(baseURL: url, token: nil).signIn(email: email, password: password, ldap: ldap)
        return try await finishSignIn(step, server: url)
    }

    /// Answers an authenticator step. Returns the next step (after an operator's recovery token) and the
    /// recovery codes a new enrollment gives; with codes and no step, call `finishSignIn` once they're saved.
    func answer(_ challenge: MFAChallenge, code: String, recovery: Bool) async throws -> (next: MFAChallenge?, recoveryCodes: [String], session: SessionUser?) {
        guard let url = serverURL else { throw APIError(status: 0, message: "Enter a valid server address.") }
        let answer = try await APIClient(baseURL: url, token: nil).mfaAnswer(challenge, code: code, recovery: recovery)
        // A new enrollment: the session waits until the person has seen the recovery codes.
        if case .session(let user) = answer.step, !answer.recoveryCodes.isEmpty { return (nil, answer.recoveryCodes, user) }
        return (try await finishSignIn(answer.step, server: url), [], nil)
    }

    /// Starts a PKCE device authorization request for SSO on Open WebUI v0.14.2+; nil means legacy cookie fallback.
    func beginSSODeviceAuthorization(for provider: SSOProvider) async throws -> (request: PKCEAuthRequest, url: URL)? {
        let p = PKCE.generateParameters()
        do {
            let sid = try await APIClient(baseURL: provider.server, token: nil).createAuthorizationRequest(
                name: SessionStore.deviceName(), redirectURI: p.redirectURI, state: p.state, codeChallenge: p.challenge)
            let req = PKCEAuthRequest(sessionId: sid, codeVerifier: p.verifier, state: p.state, redirectURI: p.redirectURI)
            return (req, req.authorizeURL(server: provider.server, providerId: provider.id))
        } catch let error as APIError where Self.sessionUpgradeShouldDegrade(status: error.status) {
            return nil
        }
    }

    func completeSSODeviceAuthorization(_ request: PKCEAuthRequest, code: String, server url: URL? = nil) async throws {
        guard let url = url ?? serverURL else { throw APIError(status: 0, message: "Enter a valid server address.") }
        let stored = try await APIClient(baseURL: url, token: nil).exchangeAuthorizationCode(
            sessionId: request.sessionId, code: code, codeVerifier: request.codeVerifier, redirectURI: request.redirectURI).stored
        // Validate the account before persisting the renewable session (so a pending account never writes Keychain
        // and a refresh during sessionUser() can't be overwritten by the pre-refresh `stored` snapshot).
        let user = try await APIClient(baseURL: url, token: stored.accessToken).sessionUser()
        if user.role == "pending" { throw APIError(status: 403, message: Self.pendingMessage) }
        await activateRenewableSession(stored, user: user, url: url)
    }

    private func activateRenewableSession(_ session: StoredSession, user: SessionUser, url: URL) async {
        // Clear any pre-upgrade device-local legacy token (without touching an iCloud-synced item on other devices).
        Keychain.delete(account: url.absoluteString, sync: false)
        if !SessionStore.saveLocal(session, for: url) {
            print("Linda: couldn't save the session to the Keychain; it will last until Linda quits")
        }
        UserDefaults.standard.removeObject(forKey: Self.signedOutKey(url))
        let api = makeRenewableClient(url: url, session: session)
        var signedUser = user
        signedUser.token = api.token
        await signedIn(api: api, user: signedUser)
    }

    /// Signs in with a session token the server gave another way (legacy single sign-on's cookie).
    func signIn(token: String) async throws {
        guard let url = serverURL else { throw APIError(status: 0, message: "Enter a valid server address.") }
        var user = try await APIClient(baseURL: url, token: token).sessionUser()
        user.token = token
        _ = try await finishSignIn(.session(user), server: url)
    }

    @discardableResult
    func finishSignIn(_ step: SignInStep, server url: URL? = nil) async throws -> MFAChallenge? {
        guard let url = url ?? serverURL else { throw APIError(status: 0, message: "Enter a valid server address.") }
        switch step {
        case .challenge(let challenge): return challenge
        case .pending: throw APIError(status: 403, message: Self.pendingMessage)
        case .session(let user):
            guard let token = user.token else { throw APIError(status: 0, message: "The server did not return a session.") }
            if user.role == "pending" { throw APIError(status: 403, message: Self.pendingMessage) }
            do {
                let stored = try await APIClient(baseURL: url, token: token).createNativeSession(name: SessionStore.deviceName()).stored
                await activateRenewableSession(stored, user: user, url: url)
                return nil
            } catch let error as APIError where Self.sessionUpgradeShouldDegrade(status: error.status) {
                SessionStore.deleteLocal(for: url)
                if !Keychain.save(token, account: url.absoluteString) {
                    print("Linda: couldn't save the session to the Keychain; it will last until Linda quits")
                }
                UserDefaults.standard.removeObject(forKey: Self.signedOutKey(url))
                await signedIn(api: APIClient(baseURL: url, token: token), user: user)
                return nil
            }
        }
    }

    /// Signs in with an Open WebUI API key, or an op:// reference to one. The key isn't stored: it's looked up each launch.
    func signIn(apiKey: String) async throws {
        guard let url = serverURL else { throw APIError(status: 0, message: "Enter a valid server address.") }
        let key = try await secrets.resolve(apiKey)
        let api = APIClient(baseURL: url, token: key)
        do {
            var user = try await api.sessionUser()
            user.token = key
            // Signed in here again: a session logged out of on this device no longer keeps it on the sign-in page.
            UserDefaults.standard.removeObject(forKey: Self.signedOutKey(url))
            await signedIn(api: api, user: user)
        } catch let error as APIError {
            throw Self.apiKeyRefusal(status: error.status, message: error.message).map { APIError(status: 403, message: $0) } ?? error
        }
    }

    private func signedIn(api: APIClient, user: SessionUser) async {
        self.api = api
        self.user = user
        phase = .signedIn
        socket.onAuthFailure = api.isRenewableSession ? { [weak self, weak api] in
            guard let self, let api, self.api === api, self.phase == .signedIn else { return nil }
            return try? await api.forceRefresh()
        } : nil
        if let token = api.token { socket.connect(baseURL: api.baseURL, token: token) }
        scheduleProactiveRefresh(for: api)
        await refreshAll()
        #if DEBUG
        // LINDA_PROBE: what the server offers as plugins, for checking tool and function support.
        if ProcessInfo.processInfo.environment["LINDA_PROBE"] != nil {
            for model in models where model.isPipe || !model.actions.isEmpty || !model.filters.isEmpty {
                print("LINDA probe model \(model.id) pipe=\(model.isPipe) actions=\(model.actions.map(\.id)) filters=\(model.filters.map(\.id)) defaults=\(model.defaultFilterIds)")
            }
            await reloadTools()
            print("LINDA probe tools \(tools.map(\.id)) userValves=\(userValveTools.sorted())")
            for id in userValveTools.sorted() {
                if let v = try? await api.valves("tools", id: id, user: true), let spec = v.spec,
                   let data = try? JSONEncoder().encode(spec) {
                    print("LINDA probe uservalves \(id) \(String(decoding: data, as: UTF8.self)) fields=\(ValveField.fields(from: spec).map { "\($0.key):\($0.control)" })")
                }
            }
            for tool in tools where !tool.id.hasPrefix("server:") {
                if let item: JSONValue = try? await api.get("/api/v1/tools/id/\(tool.id)"), let code = item["content"]?.string {
                    let events = code.matches(of: /["']type["']\s*:\s*["']([a-z:_]+)["']/).map { String($0.1) }
                    print("LINDA probe source \(tool.id) events=\(Set(events).sorted()) html=\(code.contains("HTMLResponse"))")
                }
            }
            if let functions: JSONValue = try? await api.get("/api/v1/functions/") {
                for f in functions.array ?? [] {
                    print("LINDA probe function \(f["id"]?.string ?? "") type=\(f["type"]?.string ?? "") active=\(f["is_active"]?.bool ?? false) global=\(f["is_global"]?.bool ?? false)")
                }
            }
        }
        #endif
    }

    /// Picks up profile changes (a new name) made in Settings.
    func reloadUser() async {
        guard let api, var fresh = try? await api.sessionUser(), self.api === api else { return }
        fresh.token = user?.token
        user = fresh
    }

    /// Whether this server's session is shared with the person's other devices through iCloud Keychain.
    /// Renewable sessions (Open WebUI v0.14.2+) are always device-local so refresh rotation never collides.
    var sessionIsShared: Bool {
        if let api {
            return api.isRenewableSession ? false : Keychain.isSynced(account: api.baseURL.absoluteString)
        }
        guard let url = serverURL else { return false }
        if Keychain.load(account: SessionStore.localAccount(for: url), sync: false) != nil { return false }
        return Keychain.isSynced(account: url.absoluteString)
    }

    /// Logs out at once: local state goes first, then the server is told without waiting for it. A session
    /// shared through iCloud Keychain stays for the other devices (deleting its token, or telling the
    /// server, which revokes it, signed them all out); `everywhere` ends it for all of them.
    func signOut(everywhere: Bool = false) async {
        let old = api
        guard let url = old?.baseURL ?? serverURL else { signOutLocally(); return }
        let isLocal = old?.isRenewableSession ?? (Keychain.load(account: SessionStore.localAccount(for: url), sync: false) != nil)
        if isLocal {
            signOutLocally(localRenewable: true)
            if let old { Task { await old.signOut() } }
            return
        }
        if Self.signOutKeepsSession(shared: Keychain.isSynced(account: url.absoluteString), everywhere: everywhere) {
            UserDefaults.standard.set(true, forKey: Self.signedOutKey(url))
            signOutLocally(deletingSession: false)
            return
        }
        UserDefaults.standard.removeObject(forKey: Self.signedOutKey(url))
        signOutLocally(localRenewable: false)
        if let old { Task { await old.signOut() } }
    }

    /// Forgets the session and everything loaded for it, without calling the server.
    private func signOutLocally(deletingSession: Bool = true, localRenewable: Bool? = nil) {
        let old = api
        proactiveRefreshTask?.cancel(); proactiveRefreshTask = nil
        socket.onAuthFailure = nil
        old?.invalidateSession()
        launchAPI?.invalidateSession(); launchAPI = nil
        if deletingSession, let url = old?.baseURL ?? serverURL {
            let isLocal = localRenewable ?? (old?.isRenewableSession ?? (Keychain.load(account: SessionStore.localAccount(for: url), sync: false) != nil))
            if isLocal {
                forgetRenewableSession(for: url)
            } else {
                Keychain.delete(account: url.absoluteString)
            }
        }
        // Questions the server is waiting on are declined before their chats (and the socket) go.
        for controller in unsavedChats + Array(controllers.values) { Self.declineQuestions(of: controller) }
        socket.disconnect()
        userSettings.reset()
        // The last machine picked is this server's: a new chat on the next one doesn't start on it.
        UserDefaults.standard.removeObject(forKey: ChatController.lastMachineKey)
        api = nil
        user = nil
        config = nil
        chats = []; pinned = []; loadedRecentChats = nil; knowledge = []; models = []
        folders = []; foldersAvailable = false; folderChats = [:]; customChats = nil; readMarks = [:]
        tools = []; machines = []; machineStatus = [:]; machinesChecked = nil; userValveTools = []; knownValveTools = []
        notices = []
        prompts = []; promptsLoaded = nil; promptsReady = false
        skills = []; skillsLoaded = nil; skillsReady = false
        workspaceEditor = nil
        replyFollowUp?.cancel(); replyFollowUp = nil
        chatListReload?.cancel(); chatListReload = nil
        chatLoad += 1
        controllers = [:]
        serverActiveChats = []
        draft = ChatController(app: self)
        selection = .newChat
        backStack = []; forwardStack = []
        openSource = nil; openArtifact = nil; openSubAgents = nil; openDocument = nil
        automations.reset()
        lastRefresh = nil
        authoringChecked = false
        documentsToolReady = false
        themeSkillChecked = false
        lastError = nil
        phase = .signedOut
    }

    // MARK: Lists

    private(set) var lastRefresh: Date?
    private(set) var isRefreshing = false

    /// Reloads from the server, at most once a minute unless forced (app activation calls it unforced).
    func refresh(force: Bool = true) async {
        guard phase == .signedIn, !isRefreshing else { return }
        if !force, let last = lastRefresh, Date().timeIntervalSince(last) < 60 { return }
        isRefreshing = true
        // An asked-for refresh also checks again which tools have per-person settings.
        if force { knownValveTools = [] }
        await refreshAll()
        isRefreshing = false
    }

    func refreshAll() async {
        guard let api else { return }
        defer { lastRefresh = Date() }
        async let config = try? api.config()
        async let models = try? api.models()
        async let settings: Void = userSettings.load(api: api)
        let loadedConfig = await config
        await settings
        guard self.api === api else { return }
        self.config = loadedConfig
        if let loadedConfig { userSettings.defaults = loadedConfig.ui?["default_interface_settings"]?.object ?? [:] }
        let loaded = await models ?? []
        guard self.api === api else { return }
        self.models = loaded.sorted { ($0.isCloudBridge ? 1 : 0, $0.name) < ($1.isCloudBridge ? 1 : 0, $1.name) }
        #if DEBUG
        if ProcessInfo.processInfo.environment["LINDA_MODELS"] != nil {
            for m in self.models { print("LINDA model \(m.id) | \(m.name) | vision=\(m.vision) explicit=\(m.visionExplicit) ctx=\(m.contextWindow.map(String.init) ?? "-")") }
        }
        #endif
        let saved = UserDefaults.standard.string(forKey: "defaultModel")
        if let saved, saved != selectedModelId, self.models.contains(where: { $0.id == saved }) {
            standingIn = true
            selectedModelId = saved
            standingIn = false
        } else if !self.models.contains(where: { $0.id == selectedModelId }), let first = self.models.first {
            standingIn = true
            selectedModelId = first.id
            standingIn = false
        }
        await reloadChats()
        await reloadKnowledge()
        await reloadTools()
        guard self.api === api else { return }
        // Once a launch: built-in tool, skill and model authoring off on any model that doesn't say yet.
        if !authoringChecked, user?.role == "admin", !self.models.isEmpty {
            authoringChecked = true
            do {
                let changed = try await Authoring.enforceDefaults(api: api, models: self.models)
                if changed > 0 { print("Linda: turned off built-in authoring on \(changed) models") }
                #if DEBUG
                if ProcessInfo.processInfo.environment["LINDA_AUTHORING_LOG"] != nil {
                    for state in try await Authoring.states(api: api, models: self.models) {
                        print("LINDA authoring", state.id, state.flags.map { "\($0)" } ?? "no row")
                    }
                }
                #endif
            } catch {
                authoringChecked = false
                print("Linda: authoring check failed:", error.localizedDescription)
            }
        }
    }
    @ObservationIgnored private var authoringChecked = false

    /// When the prompts were last asked for; nil until the slash command picker first opens.
    @ObservationIgnored private var promptsLoaded: Date?

    /// Loads the slash command prompts unless they were asked for in the last minute. A failed load
    /// keeps what was there (nothing, the first time) and is tried again a minute later.
    func loadPromptsIfStale() async {
        guard let api else { return }
        if let promptsLoaded, Date().timeIntervalSince(promptsLoaded) < 60 { return }
        promptsLoaded = Date()
        let loaded = try? await api.prompts()
        guard self.api === api else { return }
        promptsReady = true
        guard let loaded else { return }
        prompts = loaded.sorted { $0.command.localizedCaseInsensitiveCompare($1.command) == .orderedAscending }
    }

    /// When the skills were last asked for; nil until the picker or the + menu first needs them.
    @ObservationIgnored private var skillsLoaded: Date?

    /// Loads the skills unless they were asked for in the last minute. A server without skills (older
    /// versions answer 404) or a failed load leaves the list as it was, with no error shown.
    func loadSkillsIfStale() async {
        guard let api else { return }
        if let skillsLoaded, Date().timeIntervalSince(skillsLoaded) < 60 { return }
        skillsLoaded = Date()
        let loaded = try? await api.skills()
        guard self.api === api else { return }
        skillsReady = true
        guard let loaded else { return }
        skills = loaded.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Loads the skills now, after a change in Workspace › Skills, so the composer sees it at once.
    func reloadSkills() async {
        skillsLoaded = nil
        await loadSkillsIfStale()
    }

    /// Loads the prompts now, after a change in Workspace › Prompts.
    func reloadPrompts() async {
        promptsLoaded = nil
        await loadPromptsIfStale()
    }

    /// The `/` and `$` pickers' lists: prompts and skills, loaded side by side.
    func loadCommandsIfStale() async {
        async let prompts: Void = loadPromptsIfStale()
        async let skills: Void = loadSkillsIfStale()
        _ = await (prompts, skills)
    }

    /// Tool ids whose UserValves spec was already fetched; a spec is only fetched for tools not seen before.
    @ObservationIgnored private var knownValveTools: Set<String> = []

    /// Asks each machine whether it answers, at most every 30 seconds unless `force`d. Machines made from
    /// a template aren't asked: they start when a chat first uses them.
    func checkMachines(force: Bool = false) async {
        guard let api else { return }
        let list = machines
        guard !list.isEmpty else { return }
        // A machine not asked about yet (the list just loaded) is always asked.
        let unknown = list.contains { machineStatus[$0.id] == nil }
        if !force, !unknown, let machinesChecked, Date().timeIntervalSince(machinesChecked) < 30 { return }
        machinesChecked = Date()
        for machine in list where machineStatus[machine.id] == nil || machine.startsOnDemand {
            machineStatus[machine.id] = machine.startsOnDemand ? .onDemand : .checking
        }
        await withTaskGroup(of: (String, Bool).self) { group in
            for machine in list where !machine.startsOnDemand {
                group.addTask { (machine.id, await api.machineReachable(machine.id)) }
            }
            for await (id, reachable) in group where self.api === api {
                machineStatus[id] = reachable ? .online : .offline
            }
        }
    }

    /// The documents tool is on the server and goes with every turn.
    private(set) var documentsToolReady = false
    /// The Theme designer skill was checked (and installed or updated) this session.
    private var themeSkillChecked = false

    /// Reloads the person's settings for their saved themes, which the model's save_theme writes on the server.
    func refreshThemes() async {
        guard let api else { return }
        await userSettings.load(api: api)
    }

    /// Reloads the machine list. A Tether device is on it only while it's connected, so the names of
    /// devices seen are kept, for a chat whose device is offline.
    func reloadMachines() async {
        guard let api else { return }
        let loadedMachines = config?.feature("enable_tool_servers") == false ? [] : ((try? await api.machines()) ?? [])
        guard self.api === api else { return }
        machines = loadedMachines
        machineStatus = machineStatus.filter { id, _ in loadedMachines.contains { $0.id == id } }
        var names = deviceNames
        for device in loadedMachines where device.isDevice && !device.name.isEmpty { names[device.id] = device.name }
        if names != deviceNames {
            deviceNames = names
            UserDefaults.standard.set(names, forKey: Self.deviceNamesKey)
        }
    }

    static let deviceNamesKey = "lindaTetherDeviceNames"
    /// The last names of the person's Tether devices, by machine id, kept while a device is offline.
    private(set) var deviceNames: [String: String] =
        UserDefaults.standard.dictionary(forKey: AppModel.deviceNamesKey) as? [String: String] ?? [:]

    func reloadTools() async {
        guard let api else { return }
        if DocumentTool.enabled, !documentsToolReady {
            let ready = await DocumentTool.ensureInstalled(api)
            guard self.api === api else { return }
            documentsToolReady = ready
        }
        if DocumentTool.enabled, documentsToolReady, !themeSkillChecked {
            themeSkillChecked = true
            await ThemeSkill.ensureInstalled(api)
        }
        let loadedTools = ((try? await api.tools()) ?? []).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        guard self.api === api else { return }
        tools = loadedTools
        await reloadMachines()
        guard self.api === api else { return }
        let fresh = loadedTools.map(\.id).filter { !$0.hasPrefix("server:") && !knownValveTools.contains($0) }
        var withValves: Set<String> = []
        var checked: Set<String> = []
        await withTaskGroup(of: (String, Bool?).self) { group in
            for id in fresh {
                group.addTask {
                    // nil: the request failed, so ask again next time.
                    guard let spec: JSONValue = try? await api.get("/api/v1/tools/id/\(id)/valves/user/spec") else { return (id, nil) }
                    return (id, !(spec["properties"]?.object?.isEmpty ?? true))
                }
            }
            for await (id, has) in group {
                guard let has else { continue }
                checked.insert(id)
                if has { withValves.insert(id) }
            }
        }
        guard self.api === api else { return }
        let current = Set(tools.map(\.id))
        knownValveTools = knownValveTools.union(checked).intersection(current)
        userValveTools = userValveTools.union(withValves).intersection(knownValveTools)
    }

    /// Shows a plugin's toast for a few seconds.
    func notify(_ notice: PluginNotice) {
        guard !notice.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        notices.append(notice)
        if notices.count > 4 { notices.removeFirst() }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(notice.kind == "error" ? 8 : 5))
            dismiss(notice)
        }
    }

    func dismiss(_ notice: PluginNotice) { notices.removeAll { $0.id == notice.id } }

    /// Bumped by each chat list load; only the newest one may assign, so an older response can't land last.
    @ObservationIgnored private var chatLoad = 0
    /// Bumped when a folder is opened or closed here, so a list load that began before keeps that choice.
    @ObservationIgnored private var folderToggles = 0
    @ObservationIgnored private var chatListReload: Task<Void, Never>?

    func reloadChats() async {
        guard let api else { return }
        chatLoad += 1
        let mine = chatLoad
        let toggles = folderToggles
        let status = chatListStatus
        async let pins = try? api.pinnedChats()
        async let folderList = try? api.folders()
        // Folders first: with folders off for this account, their chats are listed with the rest.
        // A folder shared with this person opens and closes here only (the server keeps that for its owner).
        let loadedFolders = await folderList.map { list in
            list.map { f in var f = f; if f.isShared { f.isExpanded = sharedFoldersOpen.contains(f.id) }; return f }
        }
        let foldersOn = loadedFolders != nil
        async let all = try? api.chats(includeFolders: !foldersOn)
        let wantsCustom = status != .active
        async let custom = wantsCustom ? try? api.chats(includeFolders: !foldersOn || status != .active,
                                                         status: status.rawValue) : nil
        let open = (loadedFolders ?? folders).filter(\.isExpanded).map(\.id)
        let sharedIds = Set((loadedFolders ?? folders).filter(\.isShared).map(\.id))
        async let inFolders = foldersOn ? loadFolderChats(open, shared: sharedIds, api: api) : [:]
        async let recent = try? api.recentChats()
        let (loadedAll, loadedPins, loadedCustom, loadedInFolders, loadedRecent) = await (all, pins, custom, inFolders, recent)
        guard mine == chatLoad, self.api === api else { return }
        let newPinned = loadedPins ?? pinned
        let pinnedIds = Set(newPinned.map(\.id))
        let newChats = (loadedAll ?? chats).filter { !pinnedIds.contains($0.id) }
        pinned = newPinned
        chats = newChats
        customChats = wantsCustom ? (loadedCustom ?? customChats)?.filter { !pinnedIds.contains($0.id) } : nil
        foldersAvailable = foldersOn
        if let loadedRecent { loadedRecentChats = Self.mergedRecents([loadedRecent]) }
        // A folder opened or closed here while this loaded keeps that state (the server's copy may predate it),
        // and its chats as they are now.
        let toggled = toggles == folderToggles ? [:] : Dictionary(folders.map { ($0.id, $0.isExpanded) }) { a, _ in a }
        if var loadedFolders {
            for i in loadedFolders.indices {
                if let mine = toggled[loadedFolders[i].id] { loadedFolders[i].isExpanded = mine }
            }
            folders = loadedFolders
        }
        // Folders that closed keep nothing; open ones keep what they had when their load failed.
        let openNow = toggled.isEmpty ? open : folders.filter(\.isExpanded).map(\.id)
        folderChats = Dictionary(uniqueKeysWithValues: openNow.compactMap { id in
            (loadedInFolders[id] ?? folderChats[id]).map { (id, $0) }
        })
        noteActivity(in: newPinned + newChats + (customChats ?? []) + folderChats.values.flatMap { $0 })
    }

    /// Several folders' chats at once; a folder whose load failed is left out.
    private func loadFolderChats(_ ids: [String], shared: Set<String>, api: APIClient) async -> [String: [ChatSummary]] {
        await withTaskGroup(of: (String, [ChatSummary]?).self) { group in
            for id in ids { group.addTask { (id, try? await api.folderChats(id, shared: shared.contains(id))) } }
            var result: [String: [ChatSummary]] = [:]
            for await (id, list) in group { if let list { result[id] = list } }
            return result
        }
    }

    /// Whether a chat is archived: as its open page last read it, else as the lists have it.
    func isArchived(_ id: String) -> Bool {
        controllers[id].map(\.archived) ?? (chatSummary(id)?.archived == true)
    }

    /// Asks before deleting a chat (MainView's alert), as the web app does: the chat and its threads go for good.
    var deleteAsk: String?

    /// A chat from any list the sidebar has loaded.
    func chatSummary(_ id: String) -> ChatSummary? {
        chats.first { $0.id == id } ?? pinned.first { $0.id == id } ?? customChats?.first { $0.id == id }
            ?? folderChats.values.lazy.compactMap { $0.first { $0.id == id } }.first
    }

    /// Reloads the list shortly after socket events, once for a burst of them.
    func refreshChatList() {
        chatListReload?.cancel()
        chatListReload = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await reloadChats()
        }
    }

    func reloadKnowledge() async {
        guard let api else { return }
        if let list = try? await api.knowledgeBases(), self.api === api { knowledge = list }
    }

    var localModels: [AIModel] { models.filter { !$0.isCloudBridge } }
    var bridgeModels: [AIModel] { models.filter(\.isCloudBridge) }

    func modelName(_ id: String?) -> String {
        guard let id else { return "" }
        return models.first { $0.id == id }?.name ?? id
    }

    // MARK: Chats

    /// The chat's controller if it has one, without making it (for reading during a view update).
    func loadedController(for chatId: String) -> ChatController? { controllers[chatId] }

    func controller(for chatId: String) -> ChatController {
        if let existing = controllers[chatId] { return existing }
        let controller = ChatController(app: self, chatId: chatId)
        controllers[chatId] = controller
        return controller
    }

    /// Starts a fresh chat.
    func newChat() {
        // A first message still on its way keeps getting its events until the chat has its id.
        if draft.isStreaming { sendingDrafts.append(draft) }
        draft = ChatController(app: self)
        selection = .newChat
    }

    /// New chats whose first message is on its way, other than `draft`: the split's, and a draft that New
    /// Chat replaced. The server sends events for them before the POST returns their id.
    @ObservationIgnored private var sendingDrafts: [ChatController] = []
    private var unsavedChats: [ChatController] {
        sendingDrafts.removeAll { $0.chatId != nil || !$0.isStreaming }
        return [draft] + [splitDraft].compactMap { $0 } + sendingDrafts
    }

    /// Called once a new chat has its server id: keep it and show it in the sidebar.
    func register(_ controller: ChatController) {
        guard let id = controller.chatId else { return }
        controllers[id] = controller
        sendingDrafts.removeAll { $0 === controller }
        if controller === splitDraft {
            // The split's new chat, saved: it stays beside as that chat.
            splitDraft = nil
            if openSubAgents?.isNew == true { openSubAgents = .split(id) }
        }
        if controller === draft {
            draftJustSaved = selection == .newChat
            if draftJustSaved { savedDraftId = id }
            // Only while its page is still shown: someone who went elsewhere since sending stays there.
            if draftJustSaved { selection = .chat(id) }
            draft = ChatController(app: self)
        }
    }

    func replyFinished(_ controller: ChatController) {
        // A reply that finished in the open chat has been seen.
        if let id = controller.chatId, isOpen(id) { markRead(id) }
        if let reply = controller.path.last, !reply.isUser, reply.error == nil, !controller.stopped.contains(reply.id) {
            ReplyNotifier.shared.replyFinished(chatId: controller.chatId, title: controller.title,
                                               text: reply.text, settings: userSettings)
        }
        // The model saved or deleted a theme on the server: pick it up now, before a settings save could
        // send the old list back.
        if let reply = controller.path.last, reply.output.contains(where: DocumentTool.isThemeCall) {
            Task { await refreshThemes() }
        }
        // The model answered a comment thread: its reply is on the server (and came by event while it streamed).
        if let reply = controller.path.last, reply.output.contains(where: { item in
            DocumentTool.readOperation(of: item["name"]?.string ?? "") == .replyComment
        }) {
            Task { await controller.documentComments.reload() }
        }
        // One follow-up for a burst of replies: a newer one replaces a pending one.
        replyFollowUp?.cancel()
        replyFollowUp = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let api else { return }
            await reloadChats()
            // A reply may have made or attached a tool; pick it up for the next message.
            if let models = try? await api.models(), !models.isEmpty, self.api === api {
                let byId = Dictionary(models.map { ($0.id, $0.toolIds) }, uniquingKeysWith: { a, _ in a })
                for i in self.models.indices { self.models[i].toolIds = byId[self.models[i].id] ?? self.models[i].toolIds }
            }
            guard !Task.isCancelled else { return }
            await reloadTools()
        }
    }
    @ObservationIgnored private var replyFollowUp: Task<Void, Never>?

    /// Server questions that wait for an answer go to the chat that owns the message.
    private func routeCall(_ event: JSONValue, reply: @escaping (JSONValue) -> Void) {
        if event["data"]?["type"]?.string == "canvas:screenshot" {
            // Linda has no canvases: the server draws its own picture of the saved canvas.
            reply(.null)
            return
        }
        let owner = (unsavedChats + Array(controllers.values)).first { $0.owns(event) }
        guard let owner, owner.ask(event, reply: reply) else {
            reply(["error": "Linda can't answer this request."])
            return
        }
    }

    /// Open WebUI's Tool Permissions (Admin › Settings › Interface); off means tools always run.
    var toolPermissionsEnabled: Bool {
        #if DEBUG
        if ProcessInfo.processInfo.environment["LINDA_APPROVAL"] != nil { return true }
        #endif
        return config?.features?["enable_tool_permissions"]?.bool == true
    }
    /// Open WebUI's built-in sub-agents (Admin › Settings › Sub-agents): the model can hand work to `delegate_task`.
    var subAgentsEnabled: Bool { config?.features?["enable_subagents"]?.bool == true }
    var toolAutoReviewEnabled: Bool { config?.features?["enable_tool_permissions_auto"]?.bool == true }

    private func route(_ event: JSONValue) {
        for unsaved in unsavedChats { unsaved.handle(event) }
        for controller in controllers.values { controller.handle(event) }
        trackActivity(event)
        if event["data"]?["type"]?.string == "chat:title" || event["data"]?["type"]?.string == "chat:list" {
            refreshChatList()
        }
        if event["data"]?["type"]?.string == "access:updated" { Task { await accessUpdated() } }
        // A Tether device connected, left or changed what it offers, or an admin changed the machines.
        if event["data"]?["type"]?.string == "machines:changed" {
            Task {
                await reloadMachines()
                await checkMachines(force: true)
            }
        }
    }

    /// The account's role or permissions changed (access:updated): read the user again, and the lists with it,
    /// as the web app's refreshAccess. Demoted to pending, the account has no access: the window signs out without
    /// deleting the saved session, as the web keeps its token and shows the pending page.
    func accessUpdated() async {
        guard let api, var fresh = try? await api.sessionUser(), self.api === api else { return }
        guard fresh.role == "user" || fresh.role == "admin" else {
            signOutLocally(deletingSession: false)
            lastError = Self.pendingMessage
            phase = .signedOut
            return
        }
        fresh.token = user?.token
        user = fresh
        // Not refresh(): one already running would make this one return without the new permissions.
        knownValveTools = []
        await refreshAll()
    }

    // MARK: Working chats

    /// Chats the server says are replying or running tools, from socket events: replies started on
    /// another device or by the server, which no open controller here is streaming.
    private(set) var serverActiveChats: Set<String> = []

    /// Whether a chat is working now: a reply streaming here (tool calls included) or one the server reports.
    func isWorking(_ chatId: String) -> Bool {
        controllers[chatId]?.isStreaming == true || serverActiveChats.contains(chatId)
    }

    private func trackActivity(_ envelope: JSONValue) {
        guard let chatId = envelope["chat_id"]?.string, let event = envelope["data"],
              let type = event["type"]?.string else { return }
        let change = Self.activityChange(type: type, data: event["data"] ?? .null)
        // Only write on a change, so each streamed token doesn't redraw the sidebar.
        switch change {
        case .started? where !serverActiveChats.contains(chatId): serverActiveChats.insert(chatId)
        case .ended? where serverActiveChats.contains(chatId):
            serverActiveChats.remove(chatId)
            // A reply that ended while its chat was open has been seen.
            if isOpen(chatId) { markRead(chatId) }
        default: break
        }
    }

    /// Takes the server's `active` flags from freshly loaded lists, so a reply running when the app
    /// starts (or one whose end the socket missed) shows right.
    private func noteActivity(in list: [ChatSummary]) {
        for chat in list {
            guard let active = chat.active, active != serverActiveChats.contains(chat.id) else { continue }
            if active { serverActiveChats.insert(chat.id) } else { serverActiveChats.remove(chat.id) }
        }
    }

    /// Socket events sent under their own name: an automation's run ended.
    private func routeNamed(_ name: String, _ data: JSONValue) {
        guard name == "automation:result", let id = data["automation_id"]?.string else { return }
        Task {
            await automations.runEnded(id, api: api)
            await AutomationWatcher.shared.check()
        }
        // The chat it answered in is new or changed: the sidebar shows it.
        refreshChatList()
    }

    enum ActivityChange: Equatable { case started, ended }

    /// What a socket event says about whether its chat is working: `chat:active` says so outright,
    /// a finished completion or an error ends it, and streamed content or progress means it runs.
    static func activityChange(type: String, data: JSONValue) -> ActivityChange? {
        switch type {
        case "chat:active":
            return data["active"]?.bool == true ? .started : data["active"]?.bool == false ? .ended : nil
        case "chat:completion":
            return data["done"]?.bool == true || (data["error"].map { !$0.isNull } ?? false) ? .ended : .started
        case "chat:message:error":
            return .ended
        case "message", "chat:message:delta", "response:completion", "status":
            if type == "status", data["done"]?.bool == true { return nil }
            return .started
        default:
            return nil
        }
    }

    func perform(_ action: () async throws -> Void) async {
        do { try await action() } catch { lastError = error.localizedDescription }
    }

    /// Renames a chat, trimmed; an empty title isn't saved (the web app's ChatItem does the same).
    func rename(_ chatId: String, to newTitle: String) async {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        await perform { try await api?.renameChat(chatId, title: title) }
        controllers[chatId]?.title = title
        await reloadChats()
    }

    /// The pinned chats in the person's order (the web's pinnedOrder, or pinnedNotesOrder from before it), the
    /// ones it doesn't place after them as the server sent them.
    static func pinnedInOrder(_ chats: [ChatSummary], settings: [String: JSONValue]) -> [ChatSummary] {
        let order = (settings["pinnedOrder"] ?? settings["pinnedNotesOrder"])?.array?.compactMap(\.string) ?? []
        let position = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return chats.enumerated().sorted { a, b in
            let pa = position[a.element.id] ?? Int.max, pb = position[b.element.id] ?? Int.max
            return pa != pb ? pa < pb : a.offset < b.offset
        }.map(\.element)
    }
    var pinnedChats: [ChatSummary] { Self.pinnedInOrder(pinned, settings: userSettings.ui) }

    func togglePin(_ chatId: String) async {
        await perform { try await api?.togglePin(chatId) }
        await reloadChats()
    }

    /// A copy of a chat, holding the conversation up to `messageId` (the whole visible branch when nil),
    /// made by Open WebUI's /fork as the web app does: the copy keeps the folder, tags and pin and says what it
    /// was forked from. The copy opens; the original is unchanged. Not while a reply is being written.
    func fork(_ chatId: String, at messageId: String? = nil) async {
        guard let api else { return }
        if let chat = controllers[chatId], chat.isStreaming || (messageId ?? chat.currentId).flatMap({ chat.messages[$0] }).map({ $0.role == "assistant" && !$0.done }) == true {
            lastError = "Wait for the current response to finish before forking."
            return
        }
        // The branch on screen, as the web sends history.currentId; the server's saved one may be another.
        let point = messageId ?? controllers[chatId]?.currentId
        await perform {
            let created = try await api.forkChat(chatId, at: point)
            // The fork keeps the chat's tool switches.
            if let tools = ChatTools.load(chatId) { ChatTools.save(created.id, tools) }
            if OnePasswordChats.isOn(chatId) { OnePasswordChats.set(created.id, true) }
            await reloadChats()
            selection = .chat(created.id)
        }
    }

    /// Archives a chat, or unarchives an archived one (the server's toggle); an archived chat closes.
    func archive(_ chatId: String, archived: Bool? = nil) async {
        let wasArchived = archived ?? isArchived(chatId)
        var done = false
        await perform { try await api?.toggleArchive(chatId); done = true }
        guard done else { return }
        controllers[chatId]?.archived = !wasArchived
        if !wasArchived, selection == .chat(chatId) { selection = .newChat }
        await reloadChats()
    }

    func delete(_ chatId: String) async {
        guard let api else { return }
        do {
            try await api.deleteChat(chatId)
        } catch let error as APIError where Self.chatAlreadyGone(status: error.status) {
            // Already deleted (on another device, or by a delete still on its way): it goes from the list here too.
        } catch {
            // Not deleted: keep the chat open and say why.
            lastError = error.localizedDescription
            return
        }
        if let controller = controllers[chatId] { Self.declineQuestions(of: controller) }
        controllers[chatId] = nil
        if selection == .chat(chatId) { selection = .newChat }
        // Nor does it stay beside, or a step back or forward, to be opened again.
        if openSubAgents?.threadId == chatId || openSubAgents?.parentChatId == chatId { openSubAgents = nil }
        backStack.removeAll { $0 == .chat(chatId) }
        forwardStack.removeAll { $0 == .chat(chatId) }
        await reloadChats()
    }

    /// After Delete All Chats: no chat stays open, beside, or a step back or forward, to be opened again.
    func forgetAllChats() {
        for controller in controllers.values { Self.declineQuestions(of: controller) }
        controllers = [:]
        openSubAgents = nil
        backStack.removeAll { if case .chat = $0 { return true } else { return false } }
        forwardStack.removeAll { if case .chat = $0 { return true } else { return false } }
        newChat()
    }

    /// Answers "no" to every question a chat is still waiting on, so a dropped chat doesn't leave
    /// the server waiting for a reply that can't come.
    private static func declineQuestions(of controller: ChatController) {
        controller.cancelQuestions { _ in true }
    }

    func isPinned(_ chatId: String) -> Bool { pinned.contains { $0.id == chatId } }

    #if DEBUG
    /// Tests: a server to talk to, without signing in.
    func useForTesting(api: APIClient) { self.api = api }
    func setConfigForTesting(_ config: ServerConfig) { self.config = config }
    func setModelsForTesting(_ list: [AIModel]) { models = list }
    func setFoldersForTesting(_ list: [ChatFolder]) { folders = list }

    /// Tests: one of the person's folders shown as shared with them, until the list next loads.
    func showFolderAsSharedForTesting(_ id: String, owner: String, writeAccess: Bool) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].ownerName = owner
        folders[i].writeAccess = writeAccess
    }

    #endif

    // MARK: Read state

    /// Whether a chat shows the unread dot: changed since it was last read, and not open or replying now.
    /// Whether a chat is on screen: the one selected, or the one open beside it in split view.
    func isOpen(_ chatId: String) -> Bool {
        selection == .chat(chatId) || (openSubAgents?.isSplit == true && openSubAgents?.threadId == chatId)
    }

    func isUnread(_ chat: ChatSummary) -> Bool {
        SidebarOrganization.isUnread(chat, isOpen: isOpen(chat.id), isWorking: isWorking(chat.id),
                                     localReadAt: readMarks[chat.id])
    }

    /// Marks a chat read up to now, here at once and on the server over the socket.
    func markRead(_ chatId: String) {
        readMarks[chatId] = Int(Date().timeIntervalSince1970)
        socket.markChatRead(chatId)
    }

    func markUnread(_ chatId: String) async {
        await perform { try await api?.markChatUnread(chatId) }
        readMarks[chatId] = nil
        await reloadChats()
    }

    /// The Chats menu's Mark all as read.
    func markAllRead() async {
        await perform { try await api?.markAllChatsRead() }
        let now = Int(Date().timeIntervalSince1970)
        for chat in pinned + chats + (customChats ?? []) { readMarks[chat.id] = now }
        await reloadChats()
    }

    // MARK: Folders

    /// Opens or closes a folder in the sidebar; the server keeps it, as the web app's sidebar does.
    func setFolderExpanded(_ folderId: String, _ expanded: Bool) {
        guard let index = folders.firstIndex(where: { $0.id == folderId }), folders[index].isExpanded != expanded else { return }
        folders[index].isExpanded = expanded
        folderToggles += 1
        if !expanded { folderChats[folderId] = nil }
        let shared = folders[index].isShared
        if shared { if expanded { sharedFoldersOpen.insert(folderId) } else { sharedFoldersOpen.remove(folderId) } }
        guard let api else { return }
        Task {
            // The server keeps a folder's open state for its owner only.
            if !shared { try? await api.setFolderExpanded(folderId, expanded) }
            guard expanded, let list = try? await api.folderChats(folderId, shared: shared), self.api === api,
                  folders.first(where: { $0.id == folderId })?.isExpanded == true else { return }
            folderChats[folderId] = list
            noteActivity(in: list)
        }
    }

    func createFolder(name: String, parentId: String?) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        await perform { try await api?.createFolder(name: name, parentId: parentId) }
        if let parentId { setFolderExpanded(parentId, true) }
        await reloadChats()
    }

    func renameFolder(_ folderId: String, to name: String) async {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        await perform { try await api?.renameFolder(folderId, name: name) }
        await reloadChats()
    }

    /// Deletes a folder and its subfolders; their chats move out to the chat list, not deleted.
    func deleteFolder(_ folderId: String) async {
        await perform { try await api?.deleteFolder(folderId, deleteContents: false) }
        await reloadChats()
    }

    func markFolderRead(_ folderId: String) async {
        await perform { try await api?.markFolderRead(folderId) }
        await reloadChats()
    }

    /// Moves a chat into a folder, or back to the chat list with nil.
    func moveChat(_ chatId: String, toFolder folderId: String?) async {
        await perform { try await api?.moveChat(chatId, toFolder: folderId) }
        await reloadChats()
    }

    /// A chat that isn't in any list loaded outside folders is in a folder whose chats aren't loaded (a closed one).
    func isProbablyInFolder(_ chatId: String) -> Bool {
        foldersAvailable && folderId(ofChat: chatId) == nil && !isPinned(chatId)
            && !chats.contains { $0.id == chatId } && !(customChats?.contains { $0.id == chatId } ?? false)
    }

    /// The folder a loaded chat is in, if any.
    func folderId(ofChat chatId: String) -> String? {
        folderChats.first { $0.value.contains { $0.id == chatId } }?.key
    }
}

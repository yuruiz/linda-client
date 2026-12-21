import Foundation

/// A file or Knowledge collection attached to the next message.
struct Attachment: Identifiable, Hashable {
    enum Kind: Hashable { case file, collection }
    enum Status: Hashable { case uploading, processing, ready, failed(String) }

    var id = UUID()
    var kind: Kind
    var name: String
    var serverId: String?
    var size: Int?
    /// For images, so Open WebUI passes them to the model as pictures.
    var contentType: String?
    var status: Status

    var isReady: Bool { status == .ready }

    var payload: JSONValue? {
        guard let serverId, isReady else { return nil }
        var object: [String: JSONValue] = [
            "type": kind == .file ? "file" : "collection",
            "id": .string(serverId),
            "name": .string(name),
        ]
        if let size { object["size"] = .number(Double(size)) }
        if let contentType {
            object["content_type"] = .string(contentType)
            object["url"] = .string(serverId)   // as Open WebUI's composer sends uploaded files
        }
        return .object(object)
    }

}

extension Attachment {
    /// An uploaded file or collection back from its `payload`, ready to send again.
    nonisolated init?(payload: JSONValue) {
        guard let id = payload["id"]?.string else { return nil }
        self.init(kind: payload["type"]?.string == "collection" ? .collection : .file,
                  name: payload["name"]?.string ?? id, serverId: id, size: payload["size"]?.int,
                  contentType: payload["content_type"]?.string, status: .ready)
    }
}

/// One conversation: its message tree, the visible branch and the reply being streamed.
@Observable
final class ChatController: Identifiable {
    let id = UUID()
    private(set) var chatId: String?
    var title: String = "New chat"
    /// The chat's own Chat Controls, as the web app saves them (chat.params): a system prompt and parameters
    /// that go over the person's settings for this chat.
    var chatParams: [String: JSONValue] = [:]
    /// For a chat forked from a branch, the message it was forked at (chat.branchPointMessageId).
    @ObservationIgnored var branchPointMessageId: String?
    /// Whether the chat is archived, as last read from the server.
    var archived = false
    /// Untouched draft switches follow Settings, including preferences loaded after the draft was created.
    /// Keep the choice separate from availability so changing models or machines doesn't erase it.
    private var webSearchChoice: Bool?
    private var imageGenerationChoice: Bool?
    private var codeInterpreterChoice: Bool?
    var webSearch: Bool {
        get { webSearchChoice ?? app?.webSearchDefault ?? false }
        set { webSearchChoice = newValue; saveTools() }
    }
    var imageGeneration: Bool {
        get { imageGenerationChoice ?? app?.imageGenerationDefault ?? false }
        set { imageGenerationChoice = newValue; saveTools() }
    }
    var codeInterpreter: Bool {
        get { codeInterpreterChoice ?? app?.codeInterpreterDefault ?? false }
        set { codeInterpreterChoice = newValue; saveTools() }
    }
    var toolIds: Set<String> = [] { didSet { saveTools() } }
    /// The model's own tools the person switched off in this chat.
    var toolsOff: Set<String> = [] { didSet { saveTools() } }

    /// Tools for a reply: the ones switched on here plus the model's own, less any switched off.
    func activeToolIds(model: String) -> Set<String> { activeToolIds(models: [model]) }

    /// The tools on for a turn asked of these models: each model's own (Chat.svelte merges them across the
    /// selected models), less those switched off here, and the ones switched on here.
    func activeToolIds(models: [String]) -> Set<String> {
        var defaults = Set(models.flatMap { id in app?.models.first { $0.id == id }?.toolIds ?? [] })
        // Documents and slides in the side panel, on for every chat unless switched off here.
        if DocumentTool.enabled, app?.documentsToolReady == true { defaults.insert(DocumentTool.id) }
        return toolIds.union(defaults.subtracting(toolsOff))
    }

    func setTool(_ id: String, on: Bool) {
        if on { toolIds.insert(id); toolsOff.remove(id) } else { toolIds.remove(id); toolsOff.insert(id) }
    }
    /// The machine this chat's code and terminal tools run on (Open Terminal), or nil for none.
    var machineId: String? { didSet { saveTools() } }

    /// UserDefaults key for the last machine picked; a new chat starts on it, as in Open WebUI's web app.
    static let lastMachineKey = "machines.last"

    /// Picks the chat's machine from the machine picker: remembered for new chats, and saved on the
    /// server with a saved chat so the web app and other devices show the same one.
    func selectMachine(_ id: String?) {
        machinePicks += 1
        machineId = id
        if let id { UserDefaults.standard.set(id, forKey: Self.lastMachineKey) }
        else { UserDefaults.standard.removeObject(forKey: Self.lastMachineKey) }
        if let chatId, let api = app?.api {
            machineSaves += 1
            Task {
                do {
                    try await api.setChatMachine(chatId, machineId: id)
                    machineUnsaved = false
                } catch {
                    // Kept here (and sent with replies) rather than quietly undone by the next reload; picking
                    // again retries the save.
                    machineUnsaved = true
                    lastError = "Couldn't save the machine for this chat: \(error.localizedDescription)"
                }
                machineSaves -= 1
            }
        }
    }
    /// Picks made here, and saves of them still going, so a chat copy read before one is saved doesn't put
    /// the earlier machine back.
    @ObservationIgnored private var machinePicks = 0
    @ObservationIgnored private var machineSaves = 0
    @ObservationIgnored private var machineUnsaved = false
    /// Skills switched on for this chat from the + menu; each reply loads them (`skill_ids`).
    var skillIds: Set<String> = [] { didSet { saveTools() } }

    func setSkill(_ id: String, on: Bool) {
        if on { skillIds.insert(id) } else { skillIds.remove(id) }
    }
    var filterIds: Set<String> = [] { didSet { saveTools() } }
    /// The model's default filters the person switched off in this chat.
    var filtersOff: Set<String> = [] { didSet { saveTools() } }
    private var restoringTools = false

    /// Switchable filters for a reply: the ones switched on here plus the model's defaults, less any
    /// switched off, limited to filters the model offers (as Open WebUI's composer keeps them).
    func activeFilterIds(model: String) -> Set<String> { activeFilterIds(models: [model]) }

    /// A turn shares one features payload across all its models. A model default is never a capability.
    func toolAvailability(models ids: [String]) -> (webSearch: Bool, imageGeneration: Bool, codeInterpreter: Bool) {
        guard let app else { return (false, false, false) }
        let models = ids.compactMap { id in app.models.first { $0.id == id } }
        return (app.webSearchAvailable && models.allSatisfy(\.webSearch),
                app.imageGenerationAvailable && models.allSatisfy(\.imageGeneration),
                app.codeInterpreterAvailable && machineId == nil && models.allSatisfy(\.codeInterpreter))
    }

    /// The switchable filters on for a turn asked of these models, each model's defaults merged as Chat.svelte does.
    func activeFilterIds(models: [String]) -> Set<String> {
        let infos = models.compactMap { id in app?.models.first { $0.id == id } }
        guard !infos.isEmpty else { return filterIds }
        let offered = Set(infos.flatMap { $0.filters.map(\.id) })
        return filterIds.union(Set(infos.flatMap(\.defaultFilterIds)).subtracting(filtersOff)).intersection(offered)
    }

    func setFilter(_ id: String, on: Bool) {
        if on { filterIds.insert(id); filtersOff.remove(id) } else { filterIds.remove(id); filtersOff.insert(id) }
    }

    /// The chat's tool switches are kept on this device, so they survive a relaunch.
    private func saveTools() {
        guard let chatId, !restoringTools else { return }
        ChatTools.save(chatId, ChatTools(webSearch: webSearch, imageGeneration: imageGeneration,
                                         codeInterpreter: codeInterpreter, toolIds: toolIds, toolsOff: toolsOff,
                                         machineId: machineId, filterIds: filterIds, filtersOff: filtersOff,
                                         skillIds: skillIds))
    }

    private func restoreTools() {
        guard let chatId, let saved = ChatTools.load(chatId) else { return }
        restoringTools = true
        webSearch = saved.webSearch
        imageGeneration = saved.imageGeneration ?? false
        codeInterpreter = saved.codeInterpreter ?? false
        toolIds = saved.toolIds
        toolsOff = saved.toolsOff
        machineId = saved.machineId
        filterIds = saved.filterIds
        filtersOff = saved.filtersOff ?? []
        skillIds = saved.skillIds ?? []
        restoringTools = false
        #if DEBUG
        if ProcessInfo.processInfo.environment["LINDA_TOOLS_LOG"] != nil {
            print("LINDA tools restored", chatId, saved.machineId ?? "-", saved.toolIds.sorted(), saved.webSearch)
        }
        #endif
    }
    /// The question a tool is waiting on (approve a call, or type an answer): the first of `questions`.
    var pendingQuestion: PendingQuestion? { questions.first }
    /// Questions from tools, oldest first; each is shown in turn, none is answered without the person.
    private(set) var questions: [PendingQuestion] = []
    /// Tools the person allowed for the rest of this chat; their calls are approved without asking.
    private(set) var allowedTools: Set<String> = []
    private var resolvingCalls: Set<String> = []
    /// Replies the person stopped.
    private(set) var stopped: Set<String> = []
    /// Replies whose end arrived here; a reload that hasn't caught up doesn't make them run again.
    private var finished: Set<String> = []
    /// Messages sent from here that the server hasn't returned in a load yet.
    private var unsynced: Set<String> = []
    /// Replies of turns the server didn't take, kept on screen with their error, each with the message the
    /// chat showed before that turn: a new message goes after that one, which the server has.
    private var failedTurns: [String: String?] = [:]
    /// The reply of the turn last started here, kept on screen even if a reload says otherwise.
    /// Dropped once the server's pointer reaches it or a turn after it.
    private var lastTurnReplyId: String?
    /// User messages whose 1Password request was answered automatically (once each, so it can't loop).
    @ObservationIgnored private var autoAnsweredSecrets: Set<String> = []
    /// Per streaming reply, the number (`sequence`) of the last completion event applied, as Open WebUI's
    /// messageStreams keeps it, so an event that comes twice (a reconnect replaying) isn't applied twice.
    @ObservationIgnored private var streamSequence: [String: Int] = [:]
    /// Replies catching up after a gap in their events, and the events that came meanwhile.
    @ObservationIgnored private var catchingUp: Set<String> = []
    @ObservationIgnored private var heldEvents: [String: [JSONValue]] = [:]
    /// Replies whose next load takes the server's copy even if the one here looks further along.
    @ObservationIgnored private var takeServerCopy: Set<String> = []
    /// Replies started by the server that a load was asked for, once each.
    @ObservationIgnored private var reloadedForUnknown: Set<String> = []
    /// The reload running now; a load asked for meanwhile runs once more after it, so the newest wins.
    @ObservationIgnored private var loading: Task<Void, Never>?
    @ObservationIgnored private var loadAgain = false
    /// A Stop still telling the server; the next turn waits for it, so it can't cancel the new reply.
    private var stopping: Task<Void, Never>?
    /// The latest turn on its way to the server (until the server takes it).
    private var turnRequest: Task<Void, Never>?
    /// Server runs generating the current reply, from the completion response. Stop cancels them.
    private var runIds: [String] = []
    /// The agent's to-do list for this chat (`chat:message:todos`), shown above the chat bar while it works.
    private(set) var todos: [TodoItem] = []
    private(set) var messages: [String: ChatMessage] = [:] {
        // Any change but a streamed one to a message's content may move the visible branch.
        didSet { if !changingContentOnly { pathCache = nil } }
    }
    private(set) var currentId: String?
    /// Edits the person saved to the chat's documents in the side panel (stored in the chat on the server).
    var documentEdits: [PersonDocumentEdit] = []
    /// The versions the Linda Artifacts tool stored in the chat on the server.
    var artifactStore = ArtifactStore()
    /// Stored versions already asked for again (ArtifactStore.missing), so each is fetched once.
    @ObservationIgnored var requestedArtifacts: Set<String> = []
    /// Markdown decks being made HTML (convertMarkdownDecks), by the version converted.
    @ObservationIgnored var convertingDecks: Set<String> = []
    /// A first message the server didn't take, for the split pane's composer to put back (the main column's
    /// goes through AppModel.pendingComposerText).
    struct HandedBack: Equatable { var text: String; var attachments: [Attachment] }
    var handedBack: HandedBack?
    /// The folder a new chat is created in, as Open WebUI's `folder_id` with its first message; nil for none.
    var newChatFolderId: String? {
        // A folder that runs on its own machine starts its chats there; the server refuses another one.
        didSet {
            if chatId == nil, let id = newChatFolderId, let machine = app?.folders.first(where: { $0.id == id })?.machineId,
               !machine.isEmpty { machineId = machine }
        }
    }
    /// Edits on their way to the server, kept through a reload that reads the chat before they land.
    @ObservationIgnored var savingDocumentEdits: [PersonDocumentEdit] = []
    /// Counts document edits saved here, and the recent ones with the count they were saved at, so a copy of
    /// the chat read before a save (and answering after it) doesn't take the saved edit away.
    @ObservationIgnored private(set) var documentSaves = 0
    @ObservationIgnored var savedDocumentEdits: [(count: Int, edit: PersonDocumentEdit)] = []
    /// The document whose text the person is typing in (a field open on its page or slides, or its Markdown) in
    /// the side panel, which the model's next document doesn't replace.
    @ObservationIgnored var documentBeingEdited: String?
    /// The document the side panel is editing in this chat, whose edits are saved before a request is sent, so the
    /// model sees the documents as the person left them.
    @ObservationIgnored weak var liveDocumentEdit: DocumentLiveEdit?
    /// The comments on the chat's documents (DocumentComments), made when first asked for.
    @ObservationIgnored var documentCommentStore: DocumentComments?
    /// Document tool calls whose panel was already opened as they started streaming.
    @ObservationIgnored var announcedDocumentCalls: Set<String> = []
    /// The documents last built from the branch, and what they were built from.
    @ObservationIgnored var documentCache: (key: DocumentCacheKey, documents: [ChatDocument])?
    /// The visible branch's ids for `current`, so streamed content doesn't walk the tree again.
    @ObservationIgnored private var pathCache: (current: String?, ids: [String])?
    @ObservationIgnored private var changingContentOnly = false
    /// Goes up when the view should move to the newest message: a turn was taken here,
    /// or the chat's first load filled it. Not on a version switch or a deletion.
    private(set) var scrollToEndToken = 0
    private(set) var isLoading = false
    private(set) var streamingMessageId: String? {
        didSet {
            if streamingMessageId == nil {
                streamWatchdog?.cancel()
                streamWatchdog = nil
            } else if streamingMessageId != oldValue {
                lastStreamEvent = Date()
                startStreamWatchdog()
                // A reply may hand work to sub-agents: watch the chat's threads while it runs.
                if app?.subAgentsEnabled == true { watchChildren() }
            }
        }
    }
    /// The other replies of a turn asked of several models, still being written beside `streamingMessageId`.
    /// When that one ends first, one of these takes its place, so the turn ends with the last of them.
    private(set) var streamingPeers: Set<String> = []
    /// Which version each column of a question asked of several models shows when it isn't the one
    /// followed ("question id:column" to reply id), as Open WebUI's columns keep their place.
    @ObservationIgnored private var columnPicks: [String: String] = [:]
    /// When the streaming reply last heard from the server; a long silence means its end may have been missed.
    @ObservationIgnored private var lastStreamEvent = Date()
    @ObservationIgnored private var streamWatchdog: Task<Void, Never>?
    @ObservationIgnored private var resyncing = false
    /// A cancelled request (a view went away, or a newer load replaced it) is not an error worth showing.
    var lastError: String? {
        didSet { if let lastError, ErrorText.isCancellation(lastError) { self.lastError = nil } }
    }

    /// Called when a reply finishes, so lists and titles can refresh.
    var onReplyFinished: ((ChatController) -> Void)?

    private(set) weak var app: AppModel?

    /// Whether this chat may use secrets from the 1Password vault. Off unless switched on for the chat.
    var onePassword = false {
        didSet { if let chatId { OnePasswordChats.set(chatId, onePassword) } }
    }
    /// Secrets the model asked for in its last reply, waiting for the person's yes.
    private(set) var secretRequest: SecretRequest?
    /// Values the person approved for this chat. Kept in memory only, and sent to the model
    /// with each turn without being saved in the chat.
    private var grantedSecrets: [String: String] = [:]
    private var secretsAllowedForChat = false
    private var lastCodeInterpreter = false

    struct SecretRequest: Equatable {
        var messageId: String
        var references: [String]
    }

    init(app: AppModel, chatId: String? = nil) {
        self.app = app
        self.chatId = chatId
        if let chatId { onePassword = OnePasswordChats.isOn(chatId) }
        if chatId == nil {
            machineId = UserDefaults.standard.string(forKey: Self.lastMachineKey)
        } else {
            // Existing chats without a local record keep their previous behavior.
            webSearchChoice = app.userSettings.webSearchByDefault == true
            imageGenerationChoice = false
            codeInterpreterChoice = false
            restoreTools()
        }
    }

    var isStreaming: Bool { streamingMessageId != nil }

    /// What's being typed for this chat. It stays with the chat, not the view, so text typed right after
    /// a new chat's first Send survives the page reopening as the saved chat.
    let composer = ComposerState()

    /// A message written while a reply was still coming. In a saved chat it goes to the server at once,
    /// which hands it to the running reply at its next step, as Open WebUI's web app queues it; otherwise
    /// (or when the server won't take it) it waits here and is sent when the reply finishes.
    struct Queued: Identifiable, Hashable {
        enum State: Hashable {
            /// Waiting here, sent when the reply finishes.
            case local
            /// On its way to the server's queue.
            case sending
            /// In the server's queue, under the running reply, until the server answers it.
            case server
        }
        let id = UUID()
        var text: String
        var attachments: [Attachment]
        var model: String
        /// Models asked beside `model`, for replies side by side.
        var also: [String] = []
        var codeInterpreter: Bool
        var state: State = .local
        /// The message's id on the server, once it is queued there.
        var messageId: String?
    }
    /// Messages waiting to send, in order. Stopping a reply holds the local ones until the person sends again.
    var queued: [Queued] = []
    var queueHeld = false

    func enqueue(_ text: String, attachments: [Attachment], model: String, also: [String] = [], codeInterpreter: Bool) {
        var item = Queued(text: text, attachments: attachments, model: model, also: also, codeInterpreter: codeInterpreter)
        let files = attachments.compactMap(\.payload)
        // Behind messages already waiting here, it waits too, so they go out in the order written.
        if let reply = streamingMessageId, !queued.contains(where: { $0.state == .local }),
           Self.usesServerQueue(chatId: chatId, files: files) {
            item.state = .sending
            item.messageId = UUID().uuidString.lowercased()
            queued.append(item)
            Task { await queueOnServer(item, under: reply, files: files) }
        } else {
            queued.append(item)
            queueHeld = false
        }
    }

    /// Whether a message written while a reply runs goes to the server's queue, as Open WebUI's
    /// usesBackendQueue decides: a saved chat (not a temporary one), and no file on a machine.
    static func usesServerQueue(chatId: String?, files: [JSONValue]) -> Bool {
        guard let chatId, !chatId.hasPrefix("local:") else { return false }
        return !files.contains { $0["type"]?.string == "filesystem" }
    }

    /// What the server did with a message sent with `queue: true`.
    enum QueueOutcome: Equatable {
        /// The running reply takes it at its next step (`{queued: true}`).
        case queued
        /// The reply had already finished, so the server answered it as a new turn.
        case startedTurn
        /// Refused: it waits here instead.
        case failed
    }

    static func queueOutcome(_ response: JSONValue?) -> QueueOutcome {
        guard let response, response["error"] == nil || response["error"]?.isNull == true,
              response["detail"] == nil else { return .failed }
        if response["queued"]?.bool == true { return .queued }
        return response["status"]?.bool == false ? .failed : .startedTurn
    }

    /// The fields that ask the server to queue a message under the running reply (`queue`, the reply as
    /// `parent_id`, and the message under it), as Chat.svelte sends a pending message.
    static func queueFields(under reply: String) -> [String: JSONValue] {
        ["queue": true, "parent_id": .string(reply)]
    }

    /// Sends a message written while `reply` runs to the server's queue.
    private func queueOnServer(_ item: Queued, under reply: String, files: [JSONValue]) async {
        guard let app, let api = app.api, let messageId = item.messageId else { return }
        let user = ChatMessage(id: messageId, parentId: reply, role: "user", content: item.text, files: files)
        let replies = Self.turnReplies(models: Self.turnModels(item.model, also: item.also))
        var turn = path
        if let i = turn.firstIndex(where: { $0.id == reply }) { turn = Array(turn[...i]) }
        let history = await requestHistory(turn: turn + [user], user: user)
        var body = completionBody(user: user, replies: replies, history: history,
                                  codeInterpreter: item.codeInterpreter, files: files, branch: turn)
        body.merge(Self.queueFields(under: reply)) { _, new in new }
        let response = try? await api.startCompletion(.object(body))
        guard let index = queued.firstIndex(where: { $0.id == item.id }) else {
            // Taken out of the list while it was on its way: take it off the server too.
            if Self.queueOutcome(response) == .queued, let chatId { try? await api.deleteMessage(messageId, inChat: chatId) }
            return
        }
        switch Self.queueOutcome(response) {
        case .queued:
            queued[index].state = .server
        case .startedTurn:
            // The reply was done by the time it arrived: the server answers it as a turn of its own.
            queued.remove(at: index)
            if let old = streamingMessageId { finished.insert(old); messages[old]?.done = true }
            _ = showReplies(user: user, isNewUserMessage: true, replies: replies)
            runIds = response.map(Self.runIds) ?? []
        case .failed:
            queued[index].state = .local
            queued[index].messageId = nil
            if !isStreaming { await sendNextQueued() }
        }
    }

    /// Takes a message out of the queue; one in the server's queue is deleted there, as the web does.
    /// Send now, as Open WebUI's on a queued message: the reply stops and this message is answered at once.
    /// One in the server's queue is answered by the server as the reply stops; one waiting here goes ahead
    /// of the others and is sent as the reply ends, the rest following as usual.
    func sendQueuedNow(_ id: Queued.ID) async {
        guard let item = queued.first(where: { $0.id == id }) else { return }
        switch item.state {
        case .sending:
            return
        case .server:
            if isStreaming { await stop(holdingQueue: false) }
        case .local:
            guard let reordered = Self.sendingFirst(id, in: queued) else { return }
            queued = reordered
            queueHeld = false
            if isStreaming { await stop(holdingQueue: false) }
            // Stopped before the server had the reply (nothing to end there), or nothing was running.
            if !isStreaming, queued.first?.id == id { await sendNextQueued() }
        }
    }

    /// The queue with a message waiting here moved to the front, so it's the next one sent; nil for one
    /// that isn't waiting here.
    static func sendingFirst(_ id: Queued.ID, in queue: [Queued]) -> [Queued]? {
        guard let index = queue.firstIndex(where: { $0.id == id && $0.state == .local }) else { return nil }
        var queue = queue
        let item = queue.remove(at: index)
        // After those already in the server's queue: the server answers them as the reply stops.
        let at = queue.firstIndex(where: { $0.state == .local }) ?? queue.count
        queue.insert(item, at: at)
        return queue
    }

    func removeQueued(_ item: Queued) async {
        queued.removeAll { $0.id == item.id }
        guard item.state == .server, let messageId = item.messageId, let chatId, let api = app?.api else { return }
        try? await api.deleteMessage(messageId, inChat: chatId)
    }

    /// Drops server-queued messages the server has answered (no longer pending) from the list.
    private func settleServerQueue(_ loaded: [String: ChatMessage]) {
        queued.removeAll { item in
            guard item.state == .server, let id = item.messageId else { return false }
            // Answered (no longer pending), or deleted on the server.
            guard let message = loaded[id] else { return true }
            return message.meta?["status"]?.string != "pending"
        }
    }

    /// Sends the next message waiting here, if no reply is coming.
    func sendNextQueued() async {
        guard !isStreaming, let index = queued.firstIndex(where: { $0.state == .local }) else { return }
        queueHeld = false
        let next = queued.remove(at: index)
        await send(next.text, attachments: next.attachments, model: next.model, also: next.also,
                   codeInterpreter: next.codeInterpreter)
    }
    var isEmpty: Bool { messages.isEmpty }

    /// Messages on the visible branch, oldest first.
    var path: [ChatMessage] {
        let current = currentId
        if let cached = pathCache, cached.current == current {
            return cached.ids.compactMap { messages[$0] }
        }
        var result: [ChatMessage] = []
        var cursor = current
        var seen: Set<String> = []
        while let id = cursor, let message = messages[id], seen.insert(id).inserted {
            result.append(message)
            cursor = message.parentId
        }
        result.reverse()
        pathCache = (current, result.map(\.id))
        return result
    }

    /// Changes what a message says, not where it sits in the tree, so the visible branch stays cached.
    private func updateContent(_ id: String, _ change: (inout ChatMessage) -> Void) {
        guard messages[id] != nil else { return }
        changingContentOnly = true
        defer { changingContentOnly = false }
        change(&messages[id]!)
    }

    /// Whether `id` is `ancestor` or one of its descendants (walks parents; a cycle ends the walk).
    private func isDescendant(_ id: String, of ancestor: String) -> Bool {
        var cursor: String? = id
        var seen: Set<String> = []
        while let current = cursor, seen.insert(current).inserted {
            if current == ancestor { return true }
            cursor = messages[current]?.parentId
        }
        return false
    }

    /// The last existing message down the newest branch from `id`.
    private func leaf(from id: String) -> String {
        var leaf = id
        var seen: Set<String> = [id]
        while let next = messages[leaf]?.childrenIds.last(where: { messages[$0] != nil }), seen.insert(next).inserted {
            leaf = next
        }
        return leaf
    }

    /// The newest message with no loaded replies, for a chat whose pointer is missing or unknown.
    private var newestLeaf: String? {
        messages.values.filter { !$0.childrenIds.contains { messages[$0] != nil } }
            .max { ($0.timestamp ?? 0, $0.id) < ($1.timestamp ?? 0, $1.id) }?.id
    }

    /// Branch position of a message among its siblings, e.g. (2, 3).
    func branchPosition(of message: ChatMessage) -> (index: Int, count: Int) {
        let siblings = siblings(of: message)
        return ((siblings.firstIndex(of: message.id) ?? 0) + 1, siblings.count)
    }

    /// A message's versions: its parent's children, or, for a reply to a question asked of several models,
    /// the versions in its own column.
    private func siblings(of message: ChatMessage) -> [String] {
        if let parent = message.parentId, let p = messages[parent] {
            if let column = Self.replyColumns(question: p, messages: messages)?.first(where: { $0.ids.contains(message.id) }) {
                return column.ids
            }
            return p.childrenIds
        }
        return messages.values.filter { $0.parentId == nil }.sorted { ($0.timestamp ?? 0) < ($1.timestamp ?? 0) }.map(\.id)
    }

    func switchBranch(of message: ChatMessage, by delta: Int) {
        let siblings = siblings(of: message)
        // Stops at the first and last versions, as Open WebUI's arrows do.
        guard let i = siblings.firstIndex(of: message.id), siblings.indices.contains(i + delta) else { return }
        let target = siblings[i + delta]
        guard messages[target] != nil else { return }
        showReply(target)
    }

    /// Follows this reply (its column, for a question asked of several models): the conversation goes on
    /// from it, as clicking a column does in Open WebUI.
    func showReply(_ id: String) {
        guard let message = messages[id] else { return }
        if let parent = message.parentId, let p = messages[parent],
           let column = Self.replyColumns(question: p, messages: messages)?.first(where: { $0.ids.contains(id) }) {
            columnPicks["\(parent):\(column.modelIdx)"] = id
        }
        currentId = leaf(from: id)
    }

    /// A column of replies to a question asked of several models: the model, and its versions oldest first.
    struct ReplyColumn: Equatable, Identifiable {
        var modelIdx: Int
        var model: String
        var ids: [String]
        var id: Int { modelIdx }
    }

    /// The question's replies grouped by the models it asked, as Open WebUI's MultiResponseMessages groups
    /// them: by `modelIdx`, or by model for replies saved without one. Nil for a question asked of one model.
    static func replyColumns(question: ChatMessage, messages: [String: ChatMessage]) -> [ReplyColumn]? {
        guard question.isUser, question.models.count > 1 else { return nil }
        let children = question.childrenIds.compactMap { messages[$0] }.filter { !$0.isUser }
        return question.models.enumerated().map { index, model in
            var ids = children.filter { $0.modelIdx == index }.map(\.id)
            if ids.isEmpty { ids = children.filter { $0.modelIdx == nil && $0.model == model }.map(\.id) }
            return ReplyColumn(modelIdx: index, model: model, ids: ids)
        }
    }

    /// The columns beside a reply on the visible branch, each with the version it shows: the followed one
    /// in its column, else the one last picked there, else the newest. Nil for a reply to one model.
    func replyColumns(around reply: ChatMessage) -> [(column: ReplyColumn, shown: ChatMessage)]? {
        guard let parent = reply.parentId, let question = messages[parent],
              let columns = Self.replyColumns(question: question, messages: messages) else { return nil }
        return columns.compactMap { column in
            let id = column.ids.contains(reply.id) ? reply.id
                : columnPicks["\(parent):\(column.modelIdx)"].flatMap { column.ids.contains($0) ? $0 : nil } ?? column.ids.last
            return id.flatMap { messages[$0] }.map { (column, $0) }
        }
    }

    // MARK: Loading

    /// Reloads the chat. Loads don't overlap: one asked for while another runs makes that one fetch
    /// again when it's done, so an older snapshot can never land after a newer one.
    func load() async {
        if let loading {
            loadAgain = true
            await loading.value
            return
        }
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.loadAgain = false
                await self.fetchAndApply()
            } while self.loadAgain
            self.loading = nil
        }
        loading = task
        await task.value
    }

    // MARK: Sub-agent threads

    /// The chat's threads on the server (`children`), newest first: its sub-agents with how they're doing.
    private(set) var children: [ChatChild] = []
    @ObservationIgnored private var fetchedChildren: [ChatChild] = []
    @ObservationIgnored private var childrenWatch: Task<Void, Never>?
    #if DEBUG
    /// Tests: threads shown as if the server listed them.
    var testChildren: [ChatChild] = [] { didSet { setChildren() } }
    private func setChildren() { if children != fetchedChildren + testChildren { children = fetchedChildren + testChildren } }
    #else
    private func setChildren() { if children != fetchedChildren { children = fetchedChildren } }
    #endif

    /// The sub-agents' threads of the chat's `delegate_task` calls, as the web app's Threads list, then
    /// watched while a reply or a thread runs.
    func loadChildren() async {
        await fetchChildren()
        watchChildren()
    }

    private func fetchChildren() async {
        // Servers without threads answer 404; the chat then shows the sub-agents its replies name.
        guard let chatId, !chatId.hasPrefix("local:"), let api = app?.api,
              let list = try? await api.chatChildren(chatId) else { return }
        fetchedChildren = list
        setChildren()
    }

    private var childrenNeedWatching: Bool { isStreaming || children.contains { $0.isSubAgent && $0.isActive } }

    /// Every few seconds while a reply runs or a sub-agent works or waits; the socket's `chat:children`
    /// reloads at once when it comes.
    private func watchChildren() {
        guard childrenWatch == nil, childrenNeedWatching else { return }
        childrenWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                guard let self, !Task.isCancelled else { return }
                await self.fetchChildren()
                if !self.childrenNeedWatching { self.childrenWatch = nil; return }
            }
        }
    }

    /// The thread of a `delegate_task` call: from its result, or while it runs, the server's sub-agent
    /// thread with its title.
    func subAgentChatId(for item: JSONValue, result: String?) -> String? {
        if let id = result.flatMap(SubAgent.chatId) { return id }
        guard let callId = item["call_id"]?.string ?? item["id"]?.string, !children.isEmpty else { return nil }
        var calls: [SubAgentThread.Call] = []
        for message in path {
            for call in message.output where SubAgent.isCall(call) && SubAgent.source(of: call["name"]?.string ?? "") == .native {
                guard let id = call["call_id"]?.string ?? call["id"]?.string else { continue }
                calls.append(SubAgentThread.Call(callId: id, title: SubAgentThread.serverTitle(of: call),
                                                 chatId: SubAgent.output(for: call, in: message.output).flatMap(SubAgent.chatId)))
            }
        }
        return SubAgentThread.runningCallChats(calls, children: children)[callId]
    }

    /// Stops a sub-agent's run (Open WebUI's Stop in the Threads list).
    func stopSubAgent(_ threadId: String) async {
        guard let api = app?.api else { return }
        do { try await api.cancelRuns(chatId: threadId) } catch { lastError = error.localizedDescription }
        await loadChildren()
    }

    private func fetchAndApply() async {
        guard let chatId, let api = app?.api else { return }
        Task { await loadChildren() }
        isLoading = messages.isEmpty
        defer { isLoading = false }
        do {
            let picks = machinePicks
            let saves = documentSaves
            let record = try await api.chat(chatId)
            apply(record, machineCurrent: picks == machinePicks && machineSaves == 0 && !machineUnsaved, documentSavesBefore: saves)
        } catch {
            lastError = error.localizedDescription
        }
        await settleUnfinishedReplies()
    }

    /// Replies saved as unfinished: the current one is shown as streaming when the server still runs
    /// it (started earlier, or on another device), so Stop is there for it; any other one ended without
    /// a final save (stopped, or the server restarted) and is shown as finished, with nothing spinning.
    private func settleUnfinishedReplies() async {
        // The other models' replies streaming beside the followed one are running too.
        let running: Set<String> = streamingPeers.union(streamingMessageId.map { [$0] } ?? [])
        guard !ChatHistoryMerge.abandoned(in: messages, except: running).isEmpty,
              let chatId, let api = app?.api,
              let runs: JSONValue = try? await api.get("/api/v1/chats/\(chatId)/runs") else { return }
        let ids = runs["run_ids"]?.array?.compactMap(\.string) ?? []
        if !ids.isEmpty, streamingMessageId == nil, let id = currentId, let reply = messages[id],
           reply.role == "assistant", !reply.done, !stopped.contains(id) {
            runIds = ids
            streamingMessageId = id
        }
        let live: Set<String> = streamingPeers.union(streamingMessageId.map { [$0] } ?? [])
        for id in ChatHistoryMerge.abandoned(in: messages, except: live) {
            messages[id]?.markStopped()
        }
    }

    private func apply(_ record: ChatRecord, machineCurrent: Bool = true, documentSavesBefore: Int? = nil) {
        title = record.title
        archived = record.archived
        branchPointMessageId = record.chat["branchPointMessageId"]?.string
        // The machine picked for this chat elsewhere (the web app, another device); older chats say terminal_id.
        if machineCurrent, let server = record.chat["machine_id"]?.string ?? record.chat["terminal_id"]?.string,
           !server.isEmpty, server != machineId {
            machineId = server
        } else if machineCurrent, case .null? = record.chat["machine_id"], machineId != nil {
            // "No machine", picked there.
            machineId = nil
        }
        chatParams = record.chat["params"]?.object ?? [:]
        if let saved = record.chat["todos"]?.array { todos = TodoItem.list(saved) }
        let savedEdits = PersonDocumentEdit.list(from: record.chat[PersonDocumentEdit.chatKey])
        // Edits on their way, and those saved since this copy was read, aren't in it yet.
        let savedSince = documentSavesBefore.map { before in savedDocumentEdits.filter { $0.count > before }.map(\.edit) } ?? []
        var pending: [PersonDocumentEdit] = []
        for e in savingDocumentEdits + savedSince where !savedEdits.contains(where: { $0.id == e.id }) && !pending.contains(where: { $0.id == e.id }) {
            pending.append(e)
        }
        documentEdits = savedEdits + pending
        // Versions that came by event since this copy was read stay.
        artifactStore = ArtifactStore(json: record.chat[ArtifactStore.chatKey]).merging(artifactStore)
        documentComments.load(from: record.chat[DocumentCommentStore.chatKey])
        var loaded: [String: ChatMessage] = [:]
        for (_, value) in record.chat["history"]?["messages"]?.object ?? [:] {
            if let message = ChatMessage(json: value) { loaded[message.id] = message }
        }
        // The reply streaming here: a snapshot behind what already arrived (taken before the latest
        // events) doesn't replace it; one that is finished or further along does.
        // So do the other models' replies streaming beside it.
        for live in [streamingMessageId].compactMap({ $0 }) + streamingPeers {
            guard let mine = messages[live], let theirs = loaded[live], !theirs.done, !takeServerCopy.contains(live),
                  mine.contentSize >= theirs.contentSize else { continue }
            var kept = mine
            kept.childrenIds = theirs.childrenIds + mine.childrenIds.filter { !theirs.childrenIds.contains($0) }
            loaded[live] = kept
        }
        takeServerCopy.subtract(loaded.keys)
        // The server's copy of a streaming reply includes its events up to this number.
        for (id, sequence) in record.streamSequences ?? [:] where loaded[id]?.done == false {
            if streamSequence[id].map({ sequence > $0 }) ?? true { streamSequence[id] = sequence }
        }
        unsynced.subtract(loaded.keys)
        settleServerQueue(loaded)
        if messages.isEmpty && !loaded.isEmpty { scrollToEndToken += 1 }
        messages = ChatHistoryMerge.merge(server: loaded, local: messages, stopped: stopped,
                                          finished: finished, unsynced: unsynced)
        let serverCurrent = record.chat["history"]?["currentId"]?.string
        if let streaming = streamingMessageId, messages[streaming] != nil {
            // A reply beside the followed one streaming keeps the followed one in view.
            if !(currentId.map { $0 != streaming && messages[$0]?.parentId == messages[streaming]?.parentId } ?? false) {
                currentId = streaming
            }
        } else if let mine = lastTurnReplyId, currentId == mine, messages[mine] != nil,
                  !(serverCurrent.map { messages[$0] != nil && isDescendant($0, of: mine) } ?? false) {
            // The turn just taken here stays in view, even when the server's pointer lags behind it.
        } else if let serverCurrent, messages[serverCurrent] != nil {
            currentId = serverCurrent
        } else if currentId.map({ messages[$0] == nil }) ?? true {
            // No usable pointer: show the newest branch rather than nothing.
            currentId = newestLeaf
        }
        // The server caught up with the turn taken here (or went past it): the pin has done its job.
        if let mine = lastTurnReplyId, let serverCurrent, messages[serverCurrent] != nil,
           isDescendant(serverCurrent, of: mine) {
            lastTurnReplyId = nil
        }
        streamingPeers = streamingPeers.filter { messages[$0]?.done == false }
        if let streaming = streamingMessageId, messages[streaming]?.done == true {
            // A reply beside it still being written carries the turn on.
            streamingMessageId = streamingPeers.sorted().first
            if let next = streamingMessageId { streamingPeers.remove(next) }
        }
    }

    // MARK: Sending

    /// Sends a question; with `also`, to those models too, each answering beside the others.
    /// Returns the ids of the turn's replies (none when it was queued or not sent).
    @discardableResult
    func send(_ text: String, attachments: [Attachment], model: String, also: [String] = [], codeInterpreter: Bool,
              after reply: String? = nil) async -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // A reply started since the composer handed this over: send it after that one instead of dropping it.
        if isStreaming {
            enqueue(trimmed, attachments: attachments, model: model, also: also, codeInterpreter: codeInterpreter)
            return []
        }
        let files = attachments.compactMap(\.payload)
        let user = ChatMessage(id: UUID().uuidString.lowercased(), parentId: reply ?? Self.serverParent(of: currentId, failed: failedTurns),
                               role: "user", content: trimmed, files: files)
        let replies = Self.turnReplies(models: Self.turnModels(model, also: also))
        await start(user: user, isNewUserMessage: true, replies: replies, codeInterpreter: codeInterpreter, files: files)
        return replies.map(\.id)
    }

    enum VoiceTurn { case reply(ChatMessage), failed(String), cancelled }
    /// While voice mode's turn is sent: its request says features.voice, as the web's call does.
    @ObservationIgnored private var sendingVoiceTurn = false

    /// Voice mode's turn: what was said, sent as its own turn once a reply already running has ended (so it
    /// isn't queued behind it), and the reply to that turn, never an earlier one. A turn the server didn't
    /// take is a failure to show.
    func voiceTurn(_ text: String, model: String, codeInterpreter: Bool, isCurrent: () -> Bool) async throws -> VoiceTurn {
        while isStreaming && isCurrent() { try await Task.sleep(for: .milliseconds(200)) }
        guard isCurrent() else { return .cancelled }
        sendingVoiceTurn = true
        let replyIds = await send(text, attachments: [], model: model, codeInterpreter: codeInterpreter)
        sendingVoiceTurn = false
        guard let replyId = replyIds.first else { return .failed(lastError ?? "The message wasn't sent.") }
        while isStreaming && isCurrent() { try await Task.sleep(for: .milliseconds(200)) }
        guard isCurrent() else { return .cancelled }
        guard let reply = messages[replyId] else { return .failed(lastError ?? "The message wasn't sent.") }
        if let error = reply.error, !error.isEmpty { return .failed(error) }
        return .reply(reply)
    }

    /// The models a turn asks: `model` first, then the others picked beside it, each once.
    static func turnModels(_ model: String, also: [String]) -> [String] {
        var seen: Set<String> = []
        return ([model] + also).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    /// One reply asked for in a turn: its model, its id, and its column among the question's models.
    struct TurnReply: Equatable {
        var model: String
        var id: String
        var modelIdx: Int
    }

    /// A new reply for each model, in the models' order, as Chat.svelte's sendMessage makes them.
    static func turnReplies(models: [String]) -> [TurnReply] {
        models.enumerated().map { TurnReply(model: $1, id: UUID().uuidString.lowercased(), modelIdx: $0) }
    }

    /// `message_ids` for a turn: each reply's model, id and column, as Chat.svelte's messageIdsList; the
    /// server runs one model per entry, each writing its own reply under the same question.
    static func messageIds(_ replies: [TurnReply]) -> JSONValue {
        .array(replies.map { ["model_id": .string($0.model), "message_id": .string($0.id),
                              "modelIdx": .number(Double($0.modelIdx))] })
    }

    /// Asks for another reply to the same question (a new branch). With `guidance`, the model sees the
    /// reply it is asked to revise and the hint after it, as Open WebUI's guided regenerate sends them.
    func regenerate(_ reply: ChatMessage, model: String? = nil, also: [String] = [], codeInterpreter: Bool,
                    guidance: String? = nil) async {
        guard let parent = reply.parentId, let user = messages[parent], !isStreaming else { return }
        let hint = guidance?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A new version stays in the reply's column when the question was asked of several models, and is
        // written by that column's model.
        let current = model.map { Self.turnModels($0, also: also) } ?? []
        let chosen = current.isEmpty ? nil : Self.regenerateModel(reply: reply, question: user, current: current)
        let next = TurnReply(model: chosen ?? reply.model ?? app?.selectedModelId ?? "", id: UUID().uuidString.lowercased(),
                             modelIdx: reply.modelIdx ?? 0)
        await start(user: user, isNewUserMessage: false, replies: [next],
                    codeInterpreter: codeInterpreter, files: user.files,
                    extra: hint.isEmpty ? [:] : Self.guidedRegenerationFields(prompt: hint, replyId: reply.id),
                    revising: hint.isEmpty ? nil : reply)
    }

    /// The model a new version of `reply` is asked of, as Open WebUI's regenerateResponse picks it: for a question
    /// asked of several models while several are picked, the model picked for the reply's column (or the reply's
    /// own when there is none); otherwise the first model picked.
    static func regenerateModel(reply: ChatMessage, question: ChatMessage, current: [String]) -> String? {
        guard question.models.count > 1, current.count > 1 else { return current.first }
        let column = reply.modelIdx ?? 0
        return current.indices.contains(column) ? current[column] : (reply.model ?? current.first)
    }

    /// `regeneration_prompt` and `regeneration_message_id`, as Chat.svelte sends a guided regenerate.
    static func guidedRegenerationFields(prompt: String, replyId: String) -> [String: JSONValue] {
        ["regeneration_prompt": .string(prompt), "regeneration_message_id": .string(replyId)]
    }

    /// `assistant_message_id`: the reply to go on writing, as Chat.svelte's continueResponse sends it.
    static func continueFields(replyId: String) -> [String: JSONValue] {
        ["assistant_message_id": .string(replyId)]
    }

    /// Whether this chat offers Continue Response for a reply: not for one the server didn't take, which it
    /// has nothing of to go on with (Retry sends it again).
    func offersContinue(_ reply: ChatMessage, isLatest: Bool) -> Bool {
        Self.canContinue(reply, isLatest: isLatest, isStreaming: isStreaming) && chatId != nil && failedTurns[reply.id] == nil
    }

    /// Whether Continue Response is offered for a reply: the last one, finished, not a server-written row.
    static func canContinue(_ reply: ChatMessage, isLatest: Bool, isStreaming: Bool) -> Bool {
        !reply.isUser && reply.done && isLatest && !isStreaming && reply.parentId != nil
    }

    /// Asks the model to go on with a finished reply: the server appends to the same reply, as Open WebUI's
    /// Continue Response does.
    func continueReply(_ reply: ChatMessage, codeInterpreter: Bool) async {
        // A Stop still telling the server goes first, as for a new turn: its cancel and its finish would
        // otherwise end this continuation.
        if let stopping { await stopping.value }
        // So does a stopped turn still being sent, whose run is cancelled once the server answers.
        if let turnRequest { await turnRequest.value }
        guard let app, let api = app.api, !isStreaming, let parent = reply.parentId, let user = messages[parent],
              chatId != nil, messages[reply.id] != nil, failedTurns[reply.id] == nil else { return }
        let model = reply.selectedModelId ?? reply.model ?? app.selectedModelId
        lastError = nil
        stopped.remove(reply.id)
        finished.remove(reply.id)
        messages[reply.id]?.done = false
        messages[reply.id]?.error = nil
        streamingMessageId = reply.id
        streamSequence[reply.id] = nil
        runIds = []
        await app.socket.waitUntilConnected()
        guard app.socket.sessionId != nil else {
            messages[reply.id]?.done = true
            streamingMessageId = nil
            lastError = "Not connected to the server. Try again in a moment."
            return
        }
        var branch = path
        if let i = branch.firstIndex(where: { $0.id == reply.id }) { branch = Array(branch[...i]) }
        // A reply in a column beside the followed one: the conversation up to its question, then it.
        else if let i = branch.firstIndex(where: { $0.id == parent }) { branch = Array(branch[...i]) + [reply] }
        let history = await requestHistory(turn: branch, user: user)
        // Stopped while connecting or reading secrets: nothing was asked of the server, so nothing is sent.
        guard !stopped.contains(reply.id) else { return }
        var body = completionBody(user: user, replies: [TurnReply(model: model, id: reply.id, modelIdx: reply.modelIdx ?? 0)],
                                  history: history, codeInterpreter: codeInterpreter, files: user.files, branch: branch,
                                  firstExchange: Self.isFirstExchange(chatId: chatId, turn: Array(branch.dropLast()),
                                                                      branchPoint: branchPointMessageId))
        body.merge(Self.continueFields(replyId: reply.id)) { _, new in new }
        do {
            let response = try await api.startCompletion(.object(body))
            // Stopped before the server answered: the run only now has an id to cancel, as for a new turn.
            if stopped.contains(reply.id) {
                runIds = Self.runIds(in: response)
                await cancelOnServer()
                await finishReply(reply.id)
                return
            }
            if streamingMessageId == reply.id { runIds = Self.runIds(in: response) }
        } catch {
            messages[reply.id]?.done = true
            if streamingMessageId == reply.id { streamingMessageId = nil }
            lastError = error.localizedDescription
        }
    }

    /// Sends an edited copy of a question as a new branch.
    func edit(_ message: ChatMessage, newText: String, model: String, also: [String] = [], codeInterpreter: Bool) async {
        let trimmed = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isStreaming else { return }
        let user = ChatMessage(id: UUID().uuidString.lowercased(), parentId: message.parentId, role: "user",
                               content: trimmed, files: message.files)
        await start(user: user, isNewUserMessage: true, replies: Self.turnReplies(models: Self.turnModels(model, also: also)),
                    codeInterpreter: codeInterpreter, files: message.files)
    }

    private func start(user: ChatMessage, isNewUserMessage: Bool, replies: [TurnReply], codeInterpreter: Bool,
                       files: [JSONValue], extra: [String: JSONValue] = [:], revising: ChatMessage? = nil) async {
        guard app?.api != nil, !replies.isEmpty else { return }
        lastError = nil
        secretRequest = nil
        let previousCurrentId = currentId
        let replyIds = showReplies(user: user, isNewUserMessage: isNewUserMessage, replies: replies)
        // A guided regenerate shows the model the reply it revises after the question.
        let turn = Array(path.dropLast()) + (revising.map { [$0] } ?? [])

        // One turn reaches the server at a time: an earlier turn stopped before the server answered
        // cancels its run first, and so does a Stop still telling the server, so neither cancels this reply.
        let earlier = [turnRequest, stopping].compactMap { $0 }
        let work = Task { [weak self] in
            for task in earlier { await task.value }
            guard let self else { return }
            // The turn this one was sent after may not have been taken (it was stopped before the server had
            // it): this one then goes after the last turn the server has.
            var user = user, turn = turn
            if isNewUserMessage, let moved = self.moveAfterServerTurn(user) { user = moved.user; turn = moved.turn + (revising.map { [$0] } ?? []) }
            await self.request(user: user, replies: replies.filter { replyIds.contains($0.id) },
                                isNewUserMessage: isNewUserMessage, previousCurrentId: previousCurrentId, turn: turn,
                                codeInterpreter: codeInterpreter, files: files, extra: extra)
        }
        turnRequest = work
        await work.value
        if turnRequest == work { turnRequest = nil }
    }

    /// Shows a turn right away (the question and an empty reply); the server's copy replaces it when
    /// the reply ends. Returns the reply's id.
    func showTurn(user: ChatMessage, isNewUserMessage: Bool, model: String,
                  replyId: String = UUID().uuidString.lowercased()) -> String {
        showReplies(user: user, isNewUserMessage: isNewUserMessage,
                    replies: [TurnReply(model: model, id: replyId, modelIdx: 0)]).last!
    }

    /// Shows a turn with a reply for each model asked: the last is the one followed (the visible branch
    /// goes through it, as the web app sets currentId to the last reply), the others stream beside it.
    /// Returns the replies' ids.
    @discardableResult
    func showReplies(user: ChatMessage, isNewUserMessage: Bool, replies: [TurnReply]) -> [String] {
        let ids = replies.map(\.id)
        guard let followed = ids.last else { return [] }
        // Freeze the draft defaults before the first turn can suspend or Settings can change.
        if chatId == nil, isEmpty {
            webSearchChoice = webSearch
            imageGenerationChoice = imageGeneration
            codeInterpreterChoice = codeInterpreter
        }
        var userMessage = user
        if isNewUserMessage {
            if let parent = user.parentId { messages[parent]?.childrenIds.append(user.id) }
            userMessage.childrenIds = ids
            userMessage.models = replies.map(\.model)
        } else {
            userMessage.childrenIds.append(contentsOf: ids)
        }
        messages[user.id] = userMessage
        for reply in replies {
            var message = ChatMessage(id: reply.id, parentId: user.id, role: "assistant", content: "",
                                      model: reply.model, done: false)
            message.modelIdx = reply.modelIdx
            messages[reply.id] = message
        }
        currentId = followed
        streamingMessageId = followed
        streamingPeers = Set(ids.dropLast())
        lastTurnReplyId = followed
        scrollToEndToken += 1
        unsynced.formUnion(isNewUserMessage ? [user.id] + ids : ids)
        runIds = []
        return ids
    }

    /// A turn the server didn't take, as Open WebUI handles one: in a chat the server has, it stays on screen
    /// with the error on its reply (Retry sends it again, and a new message goes after the last turn the server
    /// has), stopped or not, so what was typed isn't lost; a new chat's first message is taken back, its text
    /// and files to the composer.
    private func turnNotTaken(user: ChatMessage, replyIds: [String], isNewUserMessage: Bool, previousCurrentId: String?,
                              error: String) {
        let wasStopped = replyIds.contains { stopped.contains($0) }
        // Messages queued behind it wait (with Send Now) rather than "until the reply finishes", which won't come.
        if queued.contains(where: { $0.state == .local }) { queueHeld = true }
        guard chatId != nil else {
            rollBackTurn(user: user, replyIds: replyIds, isNewUserMessage: isNewUserMessage,
                         previousCurrentId: previousCurrentId, error: error)
            // Stopped anyway: the question just goes back, with no error.
            if wasStopped { lastError = nil }
            return
        }
        for id in replyIds {
            messages[id]?.done = true
            messages[id]?.error = error
            failedTurns[id] = .some(previousCurrentId)
        }
        streamingPeers.subtract(replyIds)
        if let streaming = streamingMessageId, replyIds.contains(streaming) { streamingMessageId = nil }
        lastError = error
    }

    /// Moves a new question whose parent turn the server didn't take (or that was taken back) to go after the
    /// last turn the server has, as `send` would have put it had it known. Returns the moved question and the
    /// branch up to it, or nil when it can stay where it is.
    private func moveAfterServerTurn(_ user: ChatMessage) -> (user: ChatMessage, turn: [ChatMessage])? {
        guard let parent = user.parentId, failedTurns[parent] != nil || messages[parent] == nil,
              var moved = messages[user.id] else { return nil }
        var target = Self.serverParent(of: parent, failed: failedTurns)
        if let id = target, messages[id] == nil { target = nil }
        messages[parent]?.childrenIds.removeAll { $0 == user.id }
        if let target { messages[target]?.childrenIds.append(user.id) }
        moved.parentId = target
        messages[user.id] = moved
        var branch: [ChatMessage] = []
        var cursor = target
        var seen: Set<String> = []
        while let id = cursor, let message = messages[id], seen.insert(id).inserted {
            branch.append(message)
            cursor = message.parentId
        }
        return (moved, branch.reversed() + [moved])
    }

    /// The message a new one goes after: the one shown, or, when that is a reply the server didn't take,
    /// the one shown before its turn.
    static func serverParent(of current: String?, failed: [String: String?]) -> String? {
        var id = current
        var seen: Set<String> = []
        while let current = id, let before = failed[current], seen.insert(current).inserted { id = before }
        return id
    }

    /// Takes back a turn the server didn't take: the local question and reply go, the chat shows what it
    /// showed before, and the error stays visible. A first message's text goes back to the composer.
    func rollBackTurn(user: ChatMessage, replyId: String, isNewUserMessage: Bool, previousCurrentId: String?,
                      error: String) {
        rollBackTurn(user: user, replyIds: [replyId], isNewUserMessage: isNewUserMessage,
                     previousCurrentId: previousCurrentId, error: error)
    }

    func rollBackTurn(user: ChatMessage, replyIds: [String], isNewUserMessage: Bool, previousCurrentId: String?,
                      error: String) {
        unsynced.subtract(isNewUserMessage ? [user.id] + replyIds : replyIds)
        for id in replyIds { messages[id] = nil }
        if isNewUserMessage {
            messages[user.id] = nil
            if let parent = user.parentId { messages[parent]?.childrenIds.removeAll { $0 == user.id } }
        } else {
            messages[user.id]?.childrenIds.removeAll { replyIds.contains($0) }
        }
        streamingPeers.subtract(replyIds)
        if let streaming = streamingMessageId, replyIds.contains(streaming) { streamingMessageId = nil }
        if let mine = lastTurnReplyId, replyIds.contains(mine) { lastTurnReplyId = nil }
        if currentId.map({ messages[$0] == nil }) ?? true {
            currentId = previousCurrentId.flatMap { messages[$0] != nil ? $0 : nil } ?? newestLeaf
        }
        lastError = error
        if isNewUserMessage, chatId == nil, let app, app.draft === self {
            app.pendingComposerText = user.content
            app.pendingComposerAttachments = user.files.compactMap(Attachment.init(payload:))
        } else if isNewUserMessage, chatId == nil, let app, app.splitDraft === self {
            // The split's new chat: back to its own pane's composer.
            handedBack = HandedBack(text: user.content, attachments: user.files.compactMap(Attachment.init(payload:)))
        } else if isNewUserMessage, chatId == nil, let app {
            // Its page was replaced meanwhile (New Chat, the split closed): the text goes to the new chat's
            // composer, after anything typed there, rather than nowhere.
            let composer = app.draft.composer
            if composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                composer.restore(user.content, skills: app.skills)
            } else {
                composer.text += "\n\n" + user.content
            }
            composer.attachments += user.files.compactMap(Attachment.init(payload:))
            app.lastError = error
        }
    }

    /// Sends a turn shown by `start` to the server.
    private func request(user: ChatMessage, replies: [TurnReply], isNewUserMessage: Bool, previousCurrentId: String?,
                         turn: [ChatMessage], codeInterpreter: Bool, files: [JSONValue],
                         extra: [String: JSONValue] = [:]) async {
        // A turn stopped before it got here is still sent, as Open WebUI sends it, and stopped once the
        // server has a run for it (below), so the question is kept; one the server doesn't take is taken back.
        guard let app, let api = app.api, let replyId = replies.last?.id else { return }
        let replyIds = replies.map(\.id)
        await app.socket.waitUntilConnected()
        // Without a session the server streams the reply in the response body, which Linda can't read.
        guard app.socket.sessionId != nil else {
            turnNotTaken(user: user, replyIds: replyIds, isNewUserMessage: isNewUserMessage,
                         previousCurrentId: previousCurrentId, error: "Not connected to the server. Try again in a moment.")
            return
        }

        lastCodeInterpreter = codeInterpreter
        let history = await requestHistory(turn: turn, user: user)
        var body = completionBody(user: user, replies: replies, history: history,
                                  codeInterpreter: codeInterpreter, files: files, branch: turn,
                                  firstExchange: Self.isFirstExchange(chatId: chatId, turn: turn, branchPoint: branchPointMessageId))
        body.merge(extra) { _, new in new }
        // A new chat that goes into a folder (Quick Ask's default): Open WebUI saves it there as it creates it.
        if chatId == nil, let newChatFolderId { body["folder_id"] = .string(newChatFolderId) }

        do {
            let response = try await api.startCompletion(.object(body))
            if chatId == nil, let newId = response["chat_id"]?.string {
                chatId = newId
                if onePassword { OnePasswordChats.set(newId, true) }
                saveTools()
                if let machineId { Task { try? await api.setChatMachine(newId, machineId: machineId) } }
                app.register(self)
                app.refreshChatList()
            }
            // Stopped before the server answered: the run only now has an id to cancel.
            if stopped.contains(replyId) {
                runIds = Self.runIds(in: response)
                await cancelOnServer()
                await finishReply(replyId)
                return
            }
            if let streaming = streamingMessageId, replyIds.contains(streaming) { runIds = Self.runIds(in: response) }
            // The socket dropped while the turn was being sent: no events will come, so reload to show it.
            if app.socket.sessionId == nil { await finishReply(replyId) }
        } catch {
            // (If the server did take it after all, its events for the unknown reply reload the chat.)
            turnNotTaken(user: user, replyIds: replyIds, isNewUserMessage: isNewUserMessage,
                         previousCurrentId: previousCurrentId, error: error.localizedDescription)
        }
    }

    /// The request's `messages`: the stored branch, with 1Password's secrets and the person's own system
    /// prompt ahead of it.
    private func requestHistory(turn: [ChatMessage], user: ChatMessage) async -> [JSONValue] {
        guard let app else { return [] }
        var history = Self.requestMessages(branch: turn)
        if history.isEmpty { history = [["role": "user", "content": .string(user.content)]] }
        if onePassword, app.secrets.hasToken {
            await addSecrets(to: &history)
        }
        // The person's own system prompt (Settings › Personalization), ahead of everything else.
        let personal = Self.systemPrompt(settings: app.userSettings.systemPrompt, chat: chatParams)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !personal.isEmpty {
            if history.first?["role"]?.string == "system", let existing = history.first?["content"]?.string {
                history[0] = ["role": "system", "content": .string(personal + "\n\n" + existing)]
            } else {
                history.insert(["role": "system", "content": .string(personal)], at: 0)
            }
        }
        // The chat's documents as they stand now (the person's edits included), for edits to quote from.
        if DocumentTool.enabled {
            await liveDocumentEdit?.flush()
            if app.documentsToolReady { await convertMarkdownDecks() }
            let docs = documents
            let viewing = app.openDocument?.chat === self ? app.openDocument?.documentId : nil
            let context = [DocumentTool.instructions(canEdit: app.documentsToolReady),
                           DocumentTool.themesContext(app.userSettings.themes),
                           DocumentTool.context(docs, viewing: viewing)].compactMap { $0 }.joined(separator: "\n\n")
            if history.first?["role"]?.string == "system", let existing = history.first?["content"]?.string {
                history[0] = ["role": "system", "content": .string(existing + "\n\n" + context)]
            } else {
                history.insert(["role": "system", "content": .string(context)], at: 0)
            }
        }
        return history
    }

    /// The request's `features`, as the web app's composer switches set them. Open WebUI offers the model a
    /// built-in tool only when its feature is on here (generate_image needs `image_generation`).
    static func features(codeInterpreter: Bool, webSearch: Bool, imageGeneration: Bool, memory: Bool,
                         voice: Bool = false) -> [String: JSONValue] {
        var features: [String: JSONValue] = ["code_interpreter": .bool(codeInterpreter), "web_search": .bool(webSearch)]
        if voice { features["voice"] = true }
        if imageGeneration { features["image_generation"] = true }
        if memory { features["memory"] = true }
        return features
    }

    /// The completion request for a turn, as the web app's sendMessageSocket builds it.
    func completionBody(user: ChatMessage, replies: [TurnReply], history: [JSONValue],
                        codeInterpreter: Bool, files: [JSONValue], branch: [ChatMessage], firstExchange: Bool = false) -> [String: JSONValue] {
        guard let app, let model = replies.first?.model else { return [:] }
        // A new version of one reply keeps the question's models, so its replies stay side by side.
        let replyModels = replies.map(\.model)
        let askedModels = user.models.count > 1 ? user.models : replyModels
        let userPayload = Self.userMessagePayload(user, models: askedModels, files: files)

        let prefs = app.userSettings
        // A regeneration can target a different model from the original question.
        let available = toolAvailability(models: user.models.count > 1 ? user.models + replyModels : replyModels)
        let features = Self.features(codeInterpreter: codeInterpreter && self.codeInterpreter && available.codeInterpreter,
                                     webSearch: webSearch && available.webSearch,
                                     imageGeneration: imageGeneration && available.imageGeneration,
                                     memory: app.memoryEnabled, voice: sendingVoiceTurn)
        var body: [String: JSONValue] = [
            "model": .string(model),
            "messages": .array(history),
            "stream": true,
            "parent_id": user.parentId.map { .string($0) } ?? .null,
            "user_message": .object(userPayload),
            "message_ids": Self.messageIds(replies),
            "features": .object(features),
            "background_tasks": .object(Self.backgroundTasks(firstExchange: firstExchange,
                                                             titleAuto: prefs.titleAuto, autoTags: prefs.autoTags,
                                                             followUps: prefs.autoFollowUps)),
            "variables": .object(Self.promptVariables(name: app.user?.name, email: app.user?.email)),
        ]
        // Settings › Models › Parameters, for every model.
        let saved = Self.requestParams(settings: prefs.requestParams, chat: chatParams)
        if !saved.isEmpty { body["params"] = .object(saved) }
        if let chatId { body["chat_id"] = .string(chatId) }
        if let sid = app.socket.sessionId { body["session_id"] = .string(sid) }
        // Every model the question asks, also when one column is asked again (the web merges selectedToolIds).
        let tools = activeToolIds(models: askedModels)
        if !tools.isEmpty { body["tool_ids"] = .array(tools.sorted().map { .string($0) }) }
        // A machine that's gone from the server's list isn't sent: the reply would fail on it.
        if let machineId, app.machines.isEmpty || app.machines.contains(where: { $0.id == machineId }) {
            body["machine_id"] = .string(machineId)
        }
        let filters = activeFilterIds(models: askedModels)
        if !filters.isEmpty { body["filter_ids"] = .array(filters.sorted().map { .string($0) }) }
        Self.addSkillIds(skillIds, to: &body)
        if app.toolPermissionsEnabled {
            let mode = ToolApprovalMode.resolved(UserDefaults.standard.string(forKey: ToolApprovalMode.storageKey),
                                                 autoEnabled: app.toolAutoReviewEnabled)
            var params = body["params"]?.object ?? [:]
            params["tool_approval_mode"] = .string(mode.rawValue)
            body["params"] = .object(params)
        }
        // The thinking level picked for this model, when its server takes one.
        if let effort = Effort.chosen(for: model), app.models.first(where: { $0.id == model })?.efforts.contains(effort) == true {
            var params = body["params"]?.object ?? [:]
            params["reasoning_effort"] = .string(effort)
            body["params"] = .object(params)
        }
        // Pictures reach the model with the message itself; the top-level list is for retrieval, as in the web app.
        let retrievalFiles = Self.requestFiles(branch: branch, current: files)
        if !retrievalFiles.isEmpty { body["files"] = .array(retrievalFiles) }
        return body
    }

    /// The request's `user_message`, as Chat.svelte sends it: the question with the models it asks.
    static func userMessagePayload(_ user: ChatMessage, models: [String], files: [JSONValue],
                                   now: Date = Date()) -> [String: JSONValue] {
        var payload: [String: JSONValue] = [
            "id": .string(user.id),
            "parentId": user.parentId.map { .string($0) } ?? .null,
            "childrenIds": [],
            "role": "user",
            "content": .string(user.content),
            "timestamp": .number(Double(Int(now.timeIntervalSince1970))),
            "models": .array(models.map { .string($0) }),
        ]
        if !files.isEmpty { payload["files"] = .array(files) }
        return payload
    }

    /// The conversation as stored, for the request's `messages`, as Open WebUI's createMessagesList gives it:
    /// each message's stored text (not the text shown, which is rebuilt from output items), and a reply's
    /// output items when it has them, as the web app sends them; replies with nothing in them are left out,
    /// as the server leaves them out of the history it replays. Messages without output items carry their
    /// `id` and `contextSummary`, as Chat.svelte sends them: context compaction records its checkpoint by the
    /// first kept message's id, and starts the next prompt from the latest summary it finds in `messages`
    /// (without them every long turn was summarized again, and the checkpoint landed on the wrong message).
    static func requestMessages(branch: [ChatMessage]) -> [JSONValue] {
        branch.compactMap { m -> JSONValue? in
            if !m.isUser, !m.output.isEmpty {
                var item: [String: JSONValue] = ["role": .string(m.role), "content": .string(m.content),
                                                 "output": .array(m.output)]
                if let model = m.model { item["model"] = .string(model) }
                return .object(item)
            }
            guard m.isUser || !m.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            var item: [String: JSONValue] = ["id": .string(m.id), "role": .string(m.role), "content": .string(m.content)]
            if let summary = m.contextSummary { item["contextSummary"] = .string(summary) }
            return .object(item)
        }
    }

    /// Whether this turn is the chat's first exchange: a new chat, or the first question asked again
    /// (Open WebUI makes the title and tags only then, so a rename sticks).
    static func isFirstExchange(chatId: String?, turn: [ChatMessage], branchPoint: String? = nil) -> Bool {
        chatId == nil || (turn.count == 1 && turn.first?.parentId == nil)
            || (branchPoint != nil && turn.last?.parentId == branchPoint)
    }

    /// `background_tasks` as the web app sends it: title and tags only for the first exchange (the keys are
    /// left out otherwise, since the server acts on a title key even when it is false), follow-ups always.
    static func backgroundTasks(firstExchange: Bool, titleAuto: Bool, autoTags: Bool, followUps: Bool) -> [String: JSONValue] {
        var tasks: [String: JSONValue] = ["follow_up_generation": .bool(followUps)]
        if firstExchange {
            tasks["title_generation"] = .bool(titleAuto)
            tasks["tags_generation"] = .bool(autoTags)
        }
        return tasks
    }

    /// Whether an attachment is a raster picture (SVG is text to the model), as Open WebUI's isRasterImageContentType.
    static func isRasterImage(_ file: JSONValue) -> Bool {
        if file["type"]?.string == "image" { return true }
        let type = (file["content_type"]?.string ?? "").split(separator: ";").first?
            .trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        return type.hasPrefix("image/") && type != "image/svg+xml"
    }

    /// The request's top-level `files`: the message's attachments less pictures, which go to the model in
    /// the message itself, as the web app sends them.
    static func retrievalFiles(_ files: [JSONValue]) -> [JSONValue] {
        files.filter { !isRasterImage($0) }
    }

    /// The request's `params`, as Chat.svelte sends them: the person's settings with the chat's own over them
    /// (those that aren't null), less what Linda sets itself or the server reads elsewhere.
    static func requestParams(settings: [String: JSONValue], chat: [String: JSONValue]) -> [String: JSONValue] {
        var params = settings
        for (key, value) in chat where !value.isNull { params[key] = value }
        if let stop = params["stop"]?.string { params["stop"] = .array(stopTokens(stop).map(JSONValue.string)) }
        else if let list = params["stop"]?.array {
            params["stop"] = .array(list.compactMap(\.string).filter { !$0.isEmpty }.map { .string(stopToken($0)) })
        }
        for key in ["system", "note_id", "stream_response", "stream_delta_chunk_size", "tool_approval_mode"] {
            params.removeValue(forKey: key)
        }
        if let controls = settings["model_controls"] { params["model_controls"] = controls }
        return params
    }

    /// The kinds of earlier attachments the web sends again with each turn (Chat.svelte's chatFiles).
    static let sentAgainKinds: Set<String> = ["doc", "text", "note", "canvas", "artifact", "chat", "collection", "folder", "file"]

    /// A stop sequence saved as text (the web's Chat Controls field): split on commas, trimmed, escapes like \n
    /// read, as Chat.svelte's getStopTokens.
    nonisolated static func stopTokens(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map(stopToken)
    }

    /// One stop sequence with its escapes read (`\n` is a line break), as the web's getStopTokens.
    nonisolated static func stopToken(_ token: String) -> String {
        let quoted = "\"" + token.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        let decoded = (try? JSONDecoder().decode(String.self, from: Data(quoted.utf8))) ?? token
        return decoded.removingPercentEncoding ?? decoded
    }

    /// The system prompt a turn goes with: the chat's own (Chat Controls), else the person's.
    static func systemPrompt(settings: String, chat: [String: JSONValue]) -> String {
        if let own = chat["system"]?.string, !own.isEmpty { return own }
        return settings
    }

    /// The request's top-level `files`, as the web app's chatFiles: what was attached earlier in this branch, then
    /// this turn's attachments, pictures left out, each once. Open WebUI offers its chat-file tools only when
    /// the request has files, and saves this list as the chat's files.
    static func requestFiles(branch: [ChatMessage], current: [JSONValue]) -> [JSONValue] {
        var result: [JSONValue] = []
        let earlier = branch.filter { $0.role == "user" }.flatMap(\.files).filter { Self.sentAgainKinds.contains($0["type"]?.string ?? "") }
        for file in retrievalFiles(earlier + current) {
            let id = file["id"]?.string
            if result.contains(where: { $0 == file || (id != nil && $0["id"]?.string == id) }) { continue }
            result.append(file)
        }
        return result
    }

    /// Prompt variables as Open WebUI's getPromptVariables fills them; the location is left "Unknown", as
    /// the web app sends it unless the person turned on sharing it.
    static func promptVariables(name: String?, email: String?, now: Date = Date(), timeZone: TimeZone = .current,
                                locale: Locale = .current) -> [String: JSONValue] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: now)
        let date = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
        let time = String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
        let weekdays = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]
        let language = locale.language.languageCode?.identifier ?? "en"
        let region = locale.region?.identifier
        return [
            "{{USER_NAME}}": .string(name ?? ""),
            "{{USER_EMAIL}}": .string(email.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown"),
            "{{USER_LOCATION}}": "Unknown",
            "{{CURRENT_DATETIME}}": .string("\(date) \(time)"),
            "{{CURRENT_DATE}}": .string(date),
            "{{CURRENT_TIME}}": .string(time),
            "{{CURRENT_WEEKDAY}}": .string(weekdays[((c.weekday ?? 1) - 1) % 7]),
            "{{CURRENT_TIMEZONE}}": .string(timeZone.identifier),
            "{{USER_LANGUAGE}}": .string(region.map { "\(language)-\($0)" } ?? language),
        ]
    }

    /// The skills switched on for the chat, as Open WebUI's + › Skills sends them; left out when none
    /// (the model's own skills are added by the server).
    static func addSkillIds(_ ids: Set<String>, to body: inout [String: JSONValue]) {
        guard !ids.isEmpty else { return }
        body["skill_ids"] = .array(ids.sorted().map { .string($0) })
    }

    /// Action buttons running now, as "action id|message id".
    private(set) var runningActions: Set<String> = []

    /// Runs an Action function on a reply, as Open WebUI's buttons under a reply do. The action can talk
    /// back while it runs (status, questions, embeds); text it returns replaces the reply's.
    func runAction(_ action: ModelAction, on message: ChatMessage) async {
        guard let app, let api = app.api, let chatId else { return }
        let key = action.id + "|" + message.id
        guard !runningActions.contains(key) else { return }
        runningActions.insert(key)
        defer { runningActions.remove(key) }
        await app.socket.waitUntilConnected()
        var turn: [ChatMessage] = []
        var cursor: String? = message.id
        var seen: Set<String> = []
        while let id = cursor, let m = messages[id], seen.insert(id).inserted { turn.append(m); cursor = m.parentId }
        let history: [JSONValue] = turn.reversed().map { m in
            var item: [String: JSONValue] = ["id": .string(m.id), "role": .string(m.role),
                                             "content": .string(m.isUser ? m.content : m.text)]
            if let timestamp = m.timestamp { item["timestamp"] = .number(Double(timestamp)) }
            if !m.sources.isEmpty { item["sources"] = .array(m.sources) }
            return .object(item)
        }
        var body: [String: JSONValue] = [
            "model": .string(message.model ?? app.selectedModelId),
            "messages": .array(history),
            "chat_id": .string(chatId),
            "id": .string(message.id),
        ]
        if let sid = app.socket.sessionId { body["session_id"] = .string(sid) }
        do {
            let result = try await api.runAction(action.id, body: .object(body))
            let returned = result["messages"]?.array ?? []
            if !returned.isEmpty {
                let stored = try await api.chat(chatId).chat["history"]?["messages"] ?? .null
                let changed = Self.actionEdits(stored: stored, returned: returned)
                if !changed.isEmpty { try await api.saveHistory(chatId, messages: changed, currentId: currentId) }
            }
        } catch {
            messages[message.id]?.error = error.localizedDescription
            app.notify(PluginNotice(kind: "error", text: "\(action.name): \(error.localizedDescription)"))
        }
        await load()
    }

    /// The stored messages an Action's returned ones change, as Chat.svelte's chatActionHandler saves them: new text
    /// keeps the old as `originalContent`, and a reply written as output items gets it in its last message item.
    static func actionEdits(stored: JSONValue, returned: [JSONValue]) -> [String: JSONValue] {
        var changed: [String: JSONValue] = [:]
        for update in returned {
            guard let id = update["id"]?.string, let content = update["content"]?.string,
                  let original = changed[id] ?? stored[id], original.object != nil else { continue }
            let shown = original["output"]?.array.map { ChatEdits.outputText($0) }.flatMap { $0.isEmpty ? nil : $0 } ?? original["content"]?.string
            guard shown != content else { continue }
            changed[id] = ChatEdits.editedReply(original, content: content)
        }
        return changed
    }

    // MARK: Rating and editing

    /// Thumbs up (1) or down (-1) on a reply, as Open WebUI's buttons save it: `annotation.rating` on the
    /// message, and a rating feedback (with a snapshot of the chat) for Admin › Evaluations.
    func rate(_ reply: ChatMessage, _ rating: Int) async {
        let before = messages[reply.id]
        messages[reply.id]?.rating = rating
        if before?.rating != rating {
            messages[reply.id]?.ratingReason = nil
            messages[reply.id]?.ratingScore = nil
        }
        if await !saveFeedback(reply, { ChatEdits.rated($0, rating: rating) }) {
            if let before { messages[reply.id] = before }
            lastError = "Couldn't save the rating."
        }
    }

    /// The rating form's Save: a reason, a comment and a 1–10 score kept with the rating, as the web app saves them.
    func saveRatingDetails(_ reply: ChatMessage, reason: String?, comment: String, score: Int?) async -> Bool {
        let before = messages[reply.id]
        messages[reply.id]?.ratingReason = reason
        messages[reply.id]?.ratingComment = comment
        messages[reply.id]?.ratingScore = score
        if await !saveFeedback(reply, { ChatEdits.annotated($0, reason: reason, comment: comment, score: score) }) {
            if let before { messages[reply.id] = before }
            lastError = "Couldn't save the feedback."
            return false
        }
        return true
    }

    /// The feedback save under way: each waits for the one before, as each reads the stored reply and writes it back
    /// whole (a thumb's save still running when the form's Save starts would otherwise write over the details).
    @ObservationIgnored private var feedbackSaving: Task<Bool, Never>?

    /// Saves the reply's annotation as `change` makes it, with the feedback item Admin › Evaluations reads.
    private func saveFeedback(_ reply: ChatMessage, _ change: @escaping (JSONValue) -> JSONValue) async -> Bool {
        let previous = feedbackSaving
        let task = Task { @MainActor [weak self] () -> Bool in
            _ = await previous?.value
            guard let self else { return false }
            return await self.saveFeedbackNow(reply, change)
        }
        feedbackSaving = task
        return await task.value
    }

    private func saveFeedbackNow(_ reply: ChatMessage, _ change: (JSONValue) -> JSONValue) async -> Bool {
        guard let chatId, let api = app?.api else { return false }
        do {
            let raw: JSONValue = try await api.get("/api/v1/chats/\(chatId)")
            let stored = raw["chat"]?["history"]?["messages"]?.object ?? [:]
            guard let original = stored[reply.id] else { throw URLError(.fileDoesNotExist) }
            var updated = change(original)
            let siblings = (reply.parentId.flatMap { stored[$0]?["childrenIds"]?.array } ?? [])
                .compactMap(\.string).filter { $0 != reply.id }.compactMap { stored[$0] }
            let index = path.firstIndex { $0.id == reply.id }.map { $0 + 1 } ?? path.count
            let known = Set(app?.models.map(\.id) ?? [])
            var bases: [String: JSONValue] = [:]
            for model in [updated["selectedModelId"]?.string ?? updated["model"]?.string] + siblings.map({ $0["model"]?.string })
            where model.map(known.contains) == true { bases[model!] = .null }
            let feedback = ChatEdits.feedback(message: updated, siblings: siblings, messageIndex: index, chatId: chatId,
                                              chat: raw, baseModels: bases)
            let existing = original["feedbackId"]?.string
            var saved = try? await api.saveFeedback(feedback, id: existing)
            if saved == nil, existing != nil { saved = try? await api.saveFeedback(feedback, id: nil) }
            if let id = saved?["id"]?.string, id != existing, var object = updated.object {
                object["feedbackId"] = .string(id)
                updated = .object(object)
            }
            try await api.saveHistory(chatId, messages: [reply.id: updated], currentId: currentId)
            return true
        } catch {
            return false
        }
    }

    /// Changes a question in place (Save beside Send): the chat is saved, no new reply is asked for.
    func saveQuestion(_ message: ChatMessage, newText: String) async {
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text != message.content else { return }
        await saveEdited(message.id) { ChatEdits.editedQuestion($0, content: text) }
    }

    /// Rewrites a reply in place, keeping what it said as `originalContent`.
    func saveReply(_ message: ChatMessage, newText: String) async {
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStreaming else { return }
        await saveEdited(message.id) { ChatEdits.editedReply($0, content: text) }
    }

    /// Saves an edited reply as a new version beside it (Save As Copy) and shows it.
    func saveReplyCopy(_ message: ChatMessage, newText: String) async {
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isStreaming, let chatId, let api = app?.api else { return }
        let id = UUID().uuidString.lowercased()
        do {
            let record = try await api.chat(chatId)
            guard let original = record.chat["history"]?["messages"]?[message.id] else { throw URLError(.fileDoesNotExist) }
            try await api.saveHistory(chatId, messages: [id: ChatEdits.replyCopy(original, id: id, content: text)], currentId: id)
            await load()
            if messages[id] != nil { currentId = id }
        } catch {
            lastError = "Couldn't save the copy: \(error.localizedDescription)"
        }
    }

    /// Saves one stored message changed by `change`, then reloads the chat.
    private func saveEdited(_ id: String, _ change: (JSONValue) -> JSONValue) async {
        guard let chatId, let api = app?.api else { return }
        do {
            let record = try await api.chat(chatId)
            guard let original = record.chat["history"]?["messages"]?[id] else { throw URLError(.fileDoesNotExist) }
            try await api.saveHistory(chatId, messages: [id: change(original)], currentId: currentId)
        } catch {
            lastError = "Couldn't save the edit: \(error.localizedDescription)"
        }
        await load()
    }

    /// Deletes a message and its direct replies, as Open WebUI does; later turns move up to its parent.
    func deleteMessage(_ message: ChatMessage) async {
        guard let chatId, let api = app?.api, !isStreaming else { return }
        do {
            try await api.deleteMessage(message.id, inChat: chatId)
            await load()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Stops the reply at any point (thinking, a tool call, an approval, writing): it ends here at once
    /// with what has arrived, the server is told to stop, and late events for it are ignored.
    /// `holdingQueue` false (Send now) lets the messages waiting here go out as the reply ends.
    func stop(holdingQueue: Bool = true) async {
        // Messages in the server's queue are answered by the server once the reply stops.
        if holdingQueue, queued.contains(where: { $0.state == .local }) { queueHeld = true }
        let id = streamingMessageId
        for peer in Array(streamingPeers) + (id.map { [$0] } ?? []) {
            stopped.insert(peer)
            messages[peer]?.markStopped()
        }
        let peers = streamingPeers
        streamingPeers = []
        streamingMessageId = nil
        // Questions the stopped reply was waiting on go away with it.
        cancelQuestions { $0.messageId == nil || $0.messageId == id || peers.contains($0.messageId ?? "") }
        // Still waiting on the server to take the message: the send cancels once it has a run.
        guard chatId != nil || !runIds.isEmpty else { return }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.cancelOnServer()
            await self.finishReply(id)
        }
        stopping = task
        await task.value
        if stopping == task { stopping = nil }
    }

    /// Asks Open WebUI to stop generating, as its web app does: every run in the chat, or the runs
    /// this reply started when the chat isn't saved yet. The reply ends and is saved where it stopped.
    private func cancelOnServer() async {
        guard let api = app?.api else { return }
        let ids = runIds
        runIds = []
        do {
            if let chatId {
                try await api.cancelRuns(chatId: chatId)
            } else {
                for id in ids { let _: JSONValue = try await api.post("/api/v1/runs/\(id)/cancel") }
            }
        } catch {
            lastError = "Couldn't stop the reply on the server: \(error.localizedDescription)"
        }
    }

    /// Run ids from a completion response (`run_ids`, or a single `run_id` / `task_id`).
    private static func runIds(in response: JSONValue) -> [String] {
        if let ids = response["run_ids"]?.array?.compactMap(\.string), !ids.isEmpty { return ids }
        return [response["run_id"]?.string, response["task_id"]?.string].compactMap { $0 }
    }

    private func endStreaming() {
        guard let id = streamingMessageId else { return }
        finished.insert(id)
        // Replies beside it still being written: the turn goes on with them.
        streamingPeers = streamingPeers.filter { messages[$0]?.done == false && !finished.contains($0) && !stopped.contains($0) }
        if let next = streamingPeers.sorted().first {
            streamingPeers.remove(next)
            streamingMessageId = next
            return
        }
        streamingMessageId = nil
        Task { await finishReply(id) }
    }

    /// A reply beside the followed one ended: it leaves the turn's streaming set.
    private func endPeer(_ id: String) {
        finished.insert(id)
        streamingPeers.remove(id)
    }

    /// Catches up on a streaming reply whose events may have been missed (the socket dropped, the app
    /// slept): reloads it, and ends it the normal way if the server has it finished.
    func resync() async {
        guard let id = streamingMessageId, !resyncing, turnRequest == nil else { return }
        resyncing = true
        defer { resyncing = false }
        lastStreamEvent = Date()
        await load()
        // Ended meanwhile by its own event (or stopped): that path finishes it.
        guard !finished.contains(id), !stopped.contains(id) else { return }
        if streamingMessageId != id || messages[id]?.done == true {
            finished.insert(id)
            await finishReply(id)
            return
        }
        // Still unfinished, and the server runs nothing for the chat (it restarted mid-reply): it ended without a
        // final save, as the web app concludes when it lists no runs. Waiting would spin until Stop.
        guard let chatId, let api = app?.api,
              let runs: JSONValue = try? await api.get("/api/v1/chats/\(chatId)/runs"),
              runs["run_ids"]?.array?.isEmpty == true,
              streamingMessageId == id, messages[id]?.done != true, !finished.contains(id), !stopped.contains(id) else { return }
        messages[id]?.markStopped()
        finished.insert(id)
        await finishReply(id)
    }

    /// While a reply streams, resyncs it after ~20 s without an event for it.
    private func startStreamWatchdog() {
        guard streamWatchdog == nil else { return }
        streamWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, self.isStreaming else { return }
                if Date().timeIntervalSince(self.lastStreamEvent) > 20 {
                    self.lastStreamEvent = Date()
                    // Its own task: ending the reply cancels this one, which would cancel the reload.
                    Task { await self.resync() }
                }
            }
        }
    }

    /// Ends the reply `id` and reloads the chat. A newer reply started meanwhile keeps streaming.
    private func finishReply(_ id: String?) async {
        if streamingMessageId == id { streamingMessageId = nil }
        await load()
        // Paused for a tool approval, not finished: no notice, and queued messages wait for its end.
        if let id, let reply = messages[id], !reply.done, !stopped.contains(id),
           reply.output.contains(where: { ReplyContent.approvalStatuses.contains($0["status"]?.string ?? "") }) {
            return
        }
        checkSecretRequest()
        onReplyFinished?(self)
        app?.replyFinished(self)
        if !queueHeld, secretRequest == nil { await sendNextQueued() }
    }

    #if DEBUG
    /// Tests: a chat with these messages, the last one current.
    func seed(_ list: [ChatMessage], chatId: String) {
        self.chatId = chatId
        for message in list { messages[message.id] = message }
        currentId = list.last?.id
    }

    /// Tests: applies a chat as the server returned it.
    func applyForTesting(_ record: ChatRecord, documentSavesBefore: Int? = nil) { apply(record, documentSavesBefore: documentSavesBefore) }
    #endif

    /// Remembers a document edit just saved, for reloads that read the chat before it.
    func noteDocumentSaved(_ edit: PersonDocumentEdit) {
        documentSaves += 1
        savedDocumentEdits.append((documentSaves, edit))
        if savedDocumentEdits.count > 20 { savedDocumentEdits.removeFirst(savedDocumentEdits.count - 20) }
    }

    // MARK: Socket events

    /// Applies an `events` payload if it belongs to this chat.
    func owns(_ envelope: JSONValue) -> Bool {
        belongs(messageId: envelope["message_id"]?.string, chatId: envelope["chat_id"]?.string)
    }

    /// An event is this chat's when its chat id matches; the message id alone only counts when either
    /// side has no chat id yet (a new chat's first reply), since cloned chats share message ids.
    private func belongs(messageId: String?, chatId eventChatId: String?) -> Bool {
        if let chatId, let eventChatId { return chatId == eventChatId }
        return messageId.map { messages[$0] != nil } ?? false
    }

    /// Takes a question the server waits on. Returns false for kinds Linda can't show (running page code).
    func ask(_ envelope: JSONValue, reply: @escaping (JSONValue) -> Void) -> Bool {
        let event = envelope["data"] ?? .null
        let data = event["data"] ?? .null
        let kind: PendingQuestion.Kind
        switch event["type"]?.string {
        case "confirmation": kind = .confirm
        case "input":
            // `type: password` hides what's typed; `input: {type: select, options}` offers choices.
            let type = data["input"]?["type"]?.string ?? data["type"]?.string ?? ""
            let options = (data["input"]?["options"]?.array ?? data["options"]?.array ?? []).compactMap { option -> PendingQuestion.Option? in
                if let value = option.string { return .init(label: value, value: value) }
                guard let value = option["value"]?.string ?? option["value"].map({ PendingQuestion.pretty($0) ?? "" }) else { return nil }
                return .init(label: option["label"]?.string ?? value, value: value)
            }
            kind = .input(.init(placeholder: data["placeholder"]?.string ?? "", value: data["value"]?.string ?? "",
                                secure: type == "password", options: type == "select" ? options : []))
        case "request:user_input":
            // Questions with options, as Open WebUI's AskUserCard asks them.
            let prompt = AskUserPrompt(data)
            kind = .askUser(prompt)
            if let timeout = prompt.timeoutMs { expire(after: timeout, interaction: data["interaction_id"]?.string) }
        case "request:elicitation":
            // An MCP server asking for input: a form from its schema, or a link to open.
            kind = .elicitation(ElicitationRequest(data))
        case "execute":
            // A plugin's JavaScript, run as Open WebUI's web app runs it; its result goes back to the plugin.
            let code = data["code"]?.string ?? ""
            Task { @MainActor in reply(await ScriptRunner.shared.run(code)) }
            return true
        default: return false
        }
        let call = data["tool_call"]
        if case .confirm = kind, let name = call?["name"]?.string, allowedTools.contains(name) || DocumentTool.isToolName(name) {
            reply(.bool(true))
            return true
        }
        questions.append(PendingQuestion(
            messageId: envelope["message_id"]?.string,
            interactionId: data["interaction_id"]?.string,
            kind: kind,
            title: data["title"]?.string ?? call?["name"]?.string.map { "Allow \(PendingQuestion.toolTitle($0))?" } ?? "Confirm",
            message: data["message"]?.string ?? "",
            arguments: call?["arguments"].flatMap(PendingQuestion.pretty),
            toolName: call?["name"]?.string,
            reply: reply))
        return true
    }

    /// Cancels the questions that match, answering each the way its kind is cancelled.
    func cancelQuestions(where match: (PendingQuestion) -> Bool) {
        let dropped = questions.filter(match)
        questions.removeAll(where: match)
        for question in dropped { question.reply(question.cancelValue) }
    }

    /// An ask-the-user card cancels itself once its time is up, as the web app's does.
    private func expire(after milliseconds: Int, interaction: String?) {
        guard let interaction else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(milliseconds))
            self?.cancelQuestions { $0.interactionId == interaction }
        }
    }

    /// Answers an `ask_user` call the server saved as waiting (its questions came with the reply), as the
    /// web app's answerPendingAskUser does; `nil` answers decline it.
    func answerSavedAskUser(messageId: String, callId: String, answers: JSONValue?) async {
        guard let chatId, let api = app?.api, resolvingCalls.insert(callId).inserted else { return }
        defer { resolvingCalls.remove(callId) }
        if answers != nil {
            messages[messageId]?.done = false
            finished.remove(messageId)
            streamingMessageId = messageId
        }
        do {
            if let answers {
                try await api.resolveToolCall(callId, message: messageId, chat: chatId, action: "answer",
                                              extra: ["answers": answers, "timed_out": false])
            } else {
                try await api.resolveToolCall(callId, message: messageId, chat: chatId, action: "reject")
            }
        } catch {
            lastError = error.localizedDescription
            if streamingMessageId == messageId { endStreaming() }
        }
        if answers == nil { await load() }
    }

    /// Answers the question shown; the next one waiting, if any, is shown after it.
    func answer(_ value: JSONValue) {
        guard !questions.isEmpty else { return }
        questions.removeFirst().reply(value)
    }

    /// Allows this tool for the rest of the chat, and approves calls to it that are waiting.
    func allowForChat(_ toolName: String) {
        allowedTools.insert(toolName)
        let approved = questions.filter { q in
            if case .confirm = q.kind { return q.toolName == toolName }
            return false
        }
        questions.removeAll { q in approved.contains { $0.id == q.id } }
        for question in approved { question.reply(.bool(true)) }
        approveAllowedCalls()
    }

    private func approveAllowedCalls() {
        for (id, message) in messages {
            for item in message.output where item["type"]?.string == "function_call"
                && item["status"]?.string == "pending" && item["approved"]?.bool != true {
                guard let name = item["name"]?.string, allowedTools.contains(name) || DocumentTool.isToolName(name),
                      let callId = item["call_id"]?.string ?? item["id"]?.string,
                      !resolvingCalls.contains(callId) else { continue }
                resolvingCalls.insert(callId)
                Task { await resolveToolCall(messageId: id, callId: callId, approve: true) }
            }
        }
    }

    /// Allows or denies a tool call the server saved as waiting for approval.
    func resolveToolCall(messageId: String, callId: String, approve: Bool) async {
        guard let chatId, let api = app?.api else { return }
        if approve {
            messages[messageId]?.done = false
            finished.remove(messageId)
            streamingMessageId = messageId
        }
        do {
            try await api.resolveToolCall(callId, message: messageId, chat: chatId, approve: approve)
        } catch {
            lastError = error.localizedDescription
            if streamingMessageId == messageId { endStreaming() }
        }
        if !approve { await load() }
    }

    /// One step of Open WebUI's applySequencedCompletionEvent: whether a completion event is applied,
    /// skipped (already applied, or its reply is finished) or shows a gap (events were missed, so the reply
    /// is reloaded first), and the sequence number to remember after it (nil forgets it).
    struct SequenceStep: Equatable {
        enum Action: Equatable { case apply, skip, gap }
        var action: Action
        var last: Int?
    }

    static func sequenceStep(type: String, data: JSONValue, last: Int?, messageDone: Bool, allowGap: Bool = true) -> SequenceStep {
        let sequence = data["sequence"]?.int
        if type == "response:completion" {
            if messageDone { return SequenceStep(action: .skip, last: nil) }
            guard let sequence else { return SequenceStep(action: .apply, last: last) }
            if let last, sequence <= last { return SequenceStep(action: .skip, last: last) }
            if allowGap, sequence > (last ?? 0) + 1 { return SequenceStep(action: .gap, last: last) }
            return SequenceStep(action: .apply, last: sequence)
        }
        // chat:completion. Its end always goes through, so the reply finishes here.
        if data["done"]?.bool == true { return SequenceStep(action: .apply, last: nil) }
        guard data["output"]?.array != nil else { return SequenceStep(action: .apply, last: last) }
        guard let sequence else { return SequenceStep(action: .apply, last: nil) }
        if let last, sequence <= last { return SequenceStep(action: .skip, last: last) }
        return SequenceStep(action: .apply, last: sequence)
    }

    /// Whether a gap in a reply's events reloads it; off while replaying events held during a reload.
    @ObservationIgnored private var allowGap = true

    /// After a gap: loads the server's copy of the reply (which says which event it includes), then
    /// applies the events that came meanwhile, skipping those the copy already has.
    private func catchUp(_ id: String) async {
        takeServerCopy.insert(id)
        await load()
        catchingUp.remove(id)
        let held = heldEvents.removeValue(forKey: id) ?? []
        allowGap = false
        defer { allowGap = true }
        for event in held { handle(event) }
    }

    func handle(_ envelope: JSONValue) {
        let messageId = envelope["message_id"]?.string
        let eventChatId = envelope["chat_id"]?.string
        // A stopped reply's own text and steps are ignored; what the server says about the chat (title, tags,
        // follow-ups) still counts, as in the web app.
        if let messageId, stopped.contains(messageId),
           !["chat:title", "chat:tags", "chat:message:follow_ups"].contains(envelope["data"]?["type"]?.string ?? "") { return }
        guard belongs(messageId: messageId, chatId: eventChatId), let event = envelope["data"], let type = event["type"]?.string else { return }
        let data = event["data"] ?? .null
        if let messageId, messageId == streamingMessageId || streamingPeers.contains(messageId) { lastStreamEvent = Date() }
        // A reply this chat hasn't loaded (started on another device, or by the server) ended: show it.
        let unknownReplyHere = chatId != nil && eventChatId == chatId && messageId.map { messages[$0] == nil } == true

        // A reply the server started here on its own (a queued message being answered): load it once, so
        // it shows while it streams, as the web app's refreshChat does.
        if unknownReplyHere, type == "chat:completion" || type == "response:completion", let messageId,
           data["done"]?.bool != true, reloadedForUnknown.insert(messageId).inserted {
            Task { await load() }
            return
        }

        if type == "chat:completion" || type == "response:completion", let id = messageId, let message = messages[id] {
            if catchingUp.contains(id) { heldEvents[id, default: []].append(envelope); return }
            let step = Self.sequenceStep(type: type, data: data, last: streamSequence[id], messageDone: message.done,
                                         allowGap: allowGap)
            streamSequence[id] = step.last
            switch step.action {
            case .skip: return
            case .gap:
                catchingUp.insert(id)
                heldEvents[id] = [envelope]
                Task { await catchUp(id) }
                return
            case .apply: break
            }
        }

        switch type {
        case "chat:completion":
            if unknownReplyHere, data["done"]?.bool == true { Task { await load() }; return }
            guard let id = messageId, messages[id] != nil else { return }
            if let output = data["output"]?.array {
                updateContent(id) { $0.output = output }
                approveAllowedCalls()
                announceDocuments(in: id)
                refreshArtifactsIfNeeded()
            }
            updateContent(id) { $0.applyCompletion(data) }
            if let usage = data["usage"], !usage.isNull { updateContent(id) { $0.usage = usage } }
            if let breakdown = data["contextBreakdown"], !breakdown.isNull { updateContent(id) { $0.contextBreakdown = breakdown } }
            if let error = data["error"], !error.isNull {
                let text = ChatMessage.errorText(error["content"] ?? error)
                updateContent(id) { $0.error = text.isEmpty ? "Error" : text }
            }
            if let title = data["title"]?.string, !title.isEmpty { self.title = title }
            if data["done"]?.bool == true {
                messages[id]?.done = true
                finished.insert(id)
                if streamingMessageId == id { endStreaming() } else if streamingPeers.contains(id) { endPeer(id) }
            }
        case "response:completion":
            guard let id = messageId, messages[id] != nil else { return }
            updateContent(id) { $0.apply(responseEvent: data) }
            announceDocuments(in: id)
        case "chat:title":
            if let title = data.string, !title.isEmpty {
                self.title = title
                app?.refreshChatList()
            }
        case "chat:message:error":
            if unknownReplyHere { Task { await load() }; return }
            if let id = messageId {
                messages[id]?.error = data["error"].map { ChatMessage.errorText($0["content"] ?? $0) }.flatMap { $0.isEmpty ? nil : $0 } ?? "Error"
                messages[id]?.markStopped()
                finished.insert(id)
                if streamingPeers.contains(id) { endPeer(id) }
            }
            if messageId == nil || messageId == streamingMessageId { endStreaming() }
        case "status":
            // Tools and filters report progress and results (token usage, searches) this way.
            if let id = messageId { updateContent(id) { $0.statusHistory.append(data) } }
        case "chat:children":
            // A sub-agent of this chat started or changed.
            Task { await loadChildren() }
        case "chat:outlet":
            // Outlet filters rewrote the finished reply on the server; fetch the stored version.
            Task { await load() }
        case "chat:active":
            // Only the reply streaming now; an older run ending must not end a newer one.
            if data["active"]?.bool == false {
                if let messageId, streamingPeers.contains(messageId) { endPeer(messageId) }
                else if messageId == nil || messageId == streamingMessageId { endStreaming() }
                else if unknownReplyHere { Task { await load() } }
            }
        case "message", "chat:message:delta":
            if let id = messageId, let text = data["content"]?.string { updateContent(id) { $0.appendContent(text) } }
        case "replace", "chat:message":
            if let id = messageId, let text = data["content"]?.string { updateContent(id) { $0.replaceContent(text) } }
        case "files", "chat:message:files":
            if let id = messageId, let files = data["files"]?.array { updateContent(id) { $0.files = files } }
        case "embeds", "chat:message:embeds":
            if let id = messageId, let embeds = data["embeds"]?.array { updateContent(id) { $0.embeds = embeds } }
        case "source", "citation":
            // Code runs report here too; they show in the reply's steps, not as sources.
            if let id = messageId, data["type"]?.string != "code_execution", !data.isNull { updateContent(id) { $0.sources.append(data) } }
        case "chat:message:follow_ups":
            if let id = messageId {
                let followUps = (data["follow_ups"]?.array ?? []).compactMap(\.string)
                updateContent(id) { $0.followUps = followUps }
            }
        case "notification":
            app?.notify(PluginNotice(kind: data["type"]?.string ?? "info", text: data["content"]?.string ?? ""))
        case "chat:reload", "chat:tags":
            Task { await load() }
        case "chat:message:todos":
            todos = TodoItem.list(data["todos"]?.array ?? [])
        case "context_compaction":
            // The message the summary starts from is marked, as Open WebUI shows "Context compacted" there.
            if let checkpoint = data["checkpoint_message_id"]?.string, messages[checkpoint] != nil {
                updateContent(checkpoint) { $0.contextSummary = data["context_summary"]?.string ?? "" }
            }
        case "linda:artifact":
            receiveArtifact(data)
        case "linda:comment":
            documentComments.receive(data, chatId: chatId)
        case "chat:message:favorite":
            if let id = messageId, let favorite = data["favorite"]?.bool { updateContent(id) { $0.favorite = favorite } }
        case "chat:runs:cancel":
            // The server ended the run (stopped elsewhere, or by the server): the reply ends with what it
            // has, and the questions it was waiting on go away.
            guard let id = messageId else { break }
            cancelQuestions { $0.messageId == id }
            streamSequence[id] = nil
            if let output = data["output"]?.array { updateContent(id) { $0.output = output } }
            messages[id]?.markStopped()
            finished.insert(id)
            if streamingMessageId == id { endStreaming() } else if streamingPeers.contains(id) { endPeer(id) }
        case "request:interaction:done":
            // Answered elsewhere (another device) or timed out on the server: the question goes away.
            if let interaction = data["interaction_id"]?.string {
                questions.removeAll { $0.interactionId == interaction }
            }
        default:
            break
        }
    }
}

/// How tools run, as Open WebUI's Tool Permissions name them.
enum ToolApprovalMode: String, CaseIterable {
    case full, ask, auto

    static let storageKey = "tools.approvalMode"

    /// The chosen mode, resolved the way Open WebUI does: no choice means Auto when the server
    /// offers it, else Full access; a saved Auto falls back to Ask when Auto is turned off.
    static func resolved(_ raw: String?, autoEnabled: Bool) -> ToolApprovalMode {
        switch raw.flatMap(ToolApprovalMode.init(rawValue:)) {
        case nil: autoEnabled ? .auto : .full
        case .auto: autoEnabled ? .auto : .ask
        case let mode?: mode
        }
    }

    var title: String {
        switch self {
        case .full: "Full access"
        case .ask: "Ask for approval"
        case .auto: "Auto"
        }
    }

    /// Short label for the composer button.
    var shortTitle: String {
        switch self {
        case .full: "Full access"
        case .ask: "Ask"
        case .auto: "Auto"
        }
    }

    var detail: String {
        switch self {
        case .full: "Run tools without asking for approval."
        case .ask: "Stop before each tool call until you allow or deny it."
        case .auto: "Run low-risk tools automatically. Ask before risky or unclear actions."
        }
    }

    var icon: String {
        switch self {
        case .full: "bolt"
        case .ask: "hand.raised"
        case .auto: "sparkles"
        }
    }
}

/// A question from a running tool that waits for the person.
struct PendingQuestion {
    /// Tells questions apart in the queue.
    let id = UUID()
    struct Option: Hashable { var label: String; var value: String }
    struct Input {
        var placeholder: String
        var value: String
        /// A password field: what's typed is hidden.
        var secure = false
        /// A choice from a list instead of typing.
        var options: [Option] = []
    }
    enum Kind { case confirm, input(Input), askUser(AskUserPrompt), elicitation(ElicitationRequest) }
    var messageId: String?
    /// The server's id for this question, so it can tell the app when it's answered elsewhere.
    var interactionId: String?
    var kind: Kind
    var title: String
    var message: String
    var arguments: String?
    var toolName: String?
    var reply: (JSONValue) -> Void

    /// What the server is told when the question goes away unanswered (Cancel, Stop, a timeout).
    var cancelValue: JSONValue {
        switch kind {
        case .confirm, .input: .bool(false)
        case .askUser: AskUserPrompt.cancelledReply
        case .elicitation: ElicitationRequest.cancelReply
        }
    }

    static func toolTitle(_ name: String) -> String {
        name.replacingOccurrences(of: "_", with: " ").capitalized
    }

    static func pretty(_ value: JSONValue) -> String? {
        if value.isNull { return nil }
        if let text = value.string {
            if let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) { return pretty(parsed) }
            return text
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else { return nil }
        return text == "{\n\n}" || text == "{}" ? nil : text
    }
}

// MARK: 1Password

extension ChatController {
    /// Tells the model which secrets exist (names only), and passes the values the person approved.
    /// References the person writes in their own message are filled in for the model too; the saved
    /// chat keeps the reference, not the value.
    fileprivate func addSecrets(to history: inout [JSONValue]) async {
        guard let app else { return }
        let secrets = app.secrets
        if secrets.items.isEmpty { await secrets.refresh() }
        let names = secrets.items.map { "- \($0.title)" + ($0.category.isEmpty ? "" : " (\($0.category.lowercased().replacingOccurrences(of: "_", with: " ")))") }
        var system = """
        The user has turned on 1Password for this chat. Their vault "\(secrets.vault)" has these items:
        \(names.joined(separator: "\n"))

        Secret values are never shown to you unless the user approves them. When a task needs one, reply with only request lines, \
        one per secret, and nothing else:
        [[secret: op://\(secrets.vault)/Item name/field]]
        Common fields are password, username, credential, and token. The app asks the user, then gives you the values and asks you to continue. \
        Use a secret only for the task at hand, and don't repeat its value back in your reply.
        """
        // The person's own references, filled in for the model.
        for i in history.indices {
            guard history[i]["role"]?.string == "user", let text = history[i]["content"]?.string else { continue }
            for ref in Self.references(in: text) where grantedSecrets[ref] == nil {
                if let value = try? await secrets.resolve(ref) { grantedSecrets[ref] = value }
            }
        }
        if !grantedSecrets.isEmpty {
            system += "\n\nApproved secret values (use them; never print them back):\n"
            system += grantedSecrets.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)" }.joined(separator: "\n")
        }
        history.insert(["role": "system", "content": .string(system)], at: 0)
    }

    static func references(in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: #"op://[^\s\]\)"'`]+"#) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    /// A reply made only of [[secret: …]] lines is a request for values.
    fileprivate func checkSecretRequest() {
        guard onePassword, let reply = path.last, !reply.isUser else { return }
        let lines = reply.text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let refs = lines.compactMap { line -> String? in
            guard line.hasPrefix("[[secret:"), line.hasSuffix("]]") else { return nil }
            return line.dropFirst(9).dropLast(2).trimmingCharacters(in: .whitespaces)
        }
        guard !refs.isEmpty, refs.count == lines.count, refs.allSatisfy({ $0.hasPrefix("op://") }) else { return }
        let request = SecretRequest(messageId: reply.id, references: refs)
        secretRequest = request
        // Answered by itself at most once per question, and never for a stopped reply, so a model that
        // keeps asking can't regenerate in a loop; otherwise the person decides.
        if secretsAllowedForChat || refs.allSatisfy({ grantedSecrets[$0] != nil }),
           !stopped.contains(reply.id), let question = reply.parentId,
           autoAnsweredSecrets.insert(question).inserted {
            Task { await answerSecretRequest(allow: true) }
        }
    }

    /// Looks the approved secrets up and asks the model again, now with the values.
    func answerSecretRequest(allow: Bool, forChat: Bool = false) async {
        guard let request = secretRequest, let app else { return }
        secretRequest = nil
        guard allow else { return }
        if forChat { secretsAllowedForChat = true }
        var failed: [String] = []
        for ref in request.references where grantedSecrets[ref] == nil {
            do { grantedSecrets[ref] = try await app.secrets.resolve(ref) }
            catch { failed.append(ref) }
        }
        if !failed.isEmpty {
            app.lastError = "Couldn't find \(failed.joined(separator: ", ")) in 1Password."
            if failed.count == request.references.count { return }
        }
        if let reply = messages[request.messageId] {
            await regenerate(reply, codeInterpreter: lastCodeInterpreter)
        }
    }
}

/// Locally saved choices for a chat.
struct ChatTools: Codable {
    var webSearch: Bool
    /// Added later: saved switches from before it have none.
    var imageGeneration: Bool?
    var codeInterpreter: Bool?
    var toolIds: Set<String>
    var toolsOff: Set<String>
    var machineId: String?
    var filterIds: Set<String>
    /// Added later: saved switches from before it have none.
    var filtersOff: Set<String>?
    /// Added later, like `filtersOff`.
    var skillIds: Set<String>?

    static func load(_ chatId: String) -> ChatTools? {
        UserDefaults.standard.data(forKey: "chat.tools." + chatId).flatMap { try? JSONDecoder().decode(ChatTools.self, from: $0) }
    }
    static func save(_ chatId: String, _ tools: ChatTools) {
        UserDefaults.standard.set(try? JSONEncoder().encode(tools), forKey: "chat.tools." + chatId)
    }
}

enum OnePasswordChats {
    private static let key = "onepassword.chats"
    static func isOn(_ chatId: String) -> Bool { (UserDefaults.standard.stringArray(forKey: key) ?? []).contains(chatId) }
    static func set(_ chatId: String, _ on: Bool) {
        var ids = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
        if on { ids.insert(chatId) } else { ids.remove(chatId) }
        UserDefaults.standard.set(Array(ids), forKey: key)
    }
}

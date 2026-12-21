import Foundation

// Comments on a document's passages, as in Claude Docs: each thread is anchored to a quote of the page's text,
// holds the person's comments and the model's replies, and can be resolved, deleted or sent to the model as a chat
// message. They're kept in the chat on the server, beside the person's document edits, under `chat.linda_comments`,
// keyed by document id (see DocumentCommentStore for the shape), so they sync between devices and the Linda
// Artifacts tool can read them (`list_comments`) and reply (`reply_comment(thread_id, text)`, which appends the model's
// reply on the server and sends a `linda:comment` event: DocumentComments.receive).

/// Who wrote a comment: the person, or a model by its name.
nonisolated enum DocCommentAuthor: Equatable, Sendable {
    case person
    case model(String)

    var isModel: Bool { if case .model = self { return true }; return false }
}

nonisolated struct DocComment: Equatable, Sendable, Identifiable {
    var id: String
    var author: DocCommentAuthor
    var text: String
    /// Seconds since 1970.
    var date: Double
}

/// Where a thread sits: the passage's text as the page shows it (inline Markdown left out), with a little of the
/// text before and after it, so it's found again after edits move or change what's around it.
nonisolated struct DocCommentAnchor: Equatable, Sendable {
    var quote: String
    var prefix: String
    var suffix: String
    /// The whole block was commented on (no text was selected): it's highlighted whole.
    var isBlock: Bool = false
}

nonisolated struct DocCommentThread: Equatable, Sendable, Identifiable {
    var id: String
    var documentId: String
    var anchor: DocCommentAnchor
    var comments: [DocComment]
    var resolved = false
    /// Deleted threads stay as a mark (without their comments), so merging with an older copy doesn't bring them back.
    var deleted = false
    var created: Double
    /// When it last changed: its comments, resolved or deleted.
    var updated: Double
    /// When it was last sent to the model.
    var sent: Double?

    static func newId() -> String { "thread-" + UUID().uuidString.lowercased() }
}

/// The chat's comments as stored: `chat.linda_comments` is an object keyed by document id, each an array of threads.
///
///     "linda_comments": {
///       "q3-report": [{
///         "id": "thread-…", "created": 1766000000, "updated": 1766000100, "resolved": false,
///         "anchor": {"quote": "grew 12%", "prefix": "Revenue ", "suffix": " over the quarter", "block": false},
///         "comments": [{"id": "comment-…", "author": "person", "text": "Source?", "date": 1766000000},
///                      {"id": "comment-…", "author": "model", "name": "GPT-5", "text": "Added it.", "date": 1766000100}],
///         "sent": 1766000050
///       }]
///     }
nonisolated enum DocumentCommentStore {
    static let chatKey = "linda_comments"
    /// How much text before and after the quote an anchor keeps.
    static let contextLength = 32

    static func threads(from value: JSONValue?) -> [DocCommentThread] {
        guard let documents = value?.object else { return [] }
        return documents.keys.sorted().flatMap { documentId in
            (documents[documentId]?.array ?? []).compactMap { thread(from: $0, documentId: documentId) }
        }
    }

    static func thread(from json: JSONValue, documentId: String) -> DocCommentThread? {
        guard let id = json["id"]?.string, !id.isEmpty else { return nil }
        let anchor = json["anchor"]
        let comments = (json["comments"]?.array ?? []).compactMap { c -> DocComment? in
            guard let text = c["text"]?.string else { return nil }
            let name = (c["name"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let author: DocCommentAuthor = c["author"]?.string == "model" ? .model(name.isEmpty ? "Linda" : name) : .person
            return DocComment(id: c["id"]?.string ?? UUID().uuidString.lowercased(), author: author, text: text, date: c["date"]?.double ?? 0)
        }
        let created = json["created"]?.double ?? comments.first?.date ?? 0
        return DocCommentThread(
            id: id, documentId: documentId,
            anchor: DocCommentAnchor(quote: anchor?["quote"]?.string ?? "", prefix: anchor?["prefix"]?.string ?? "",
                                     suffix: anchor?["suffix"]?.string ?? "", isBlock: anchor?["block"]?.bool ?? false),
            comments: comments, resolved: json["resolved"]?.bool ?? false, deleted: json["deleted"]?.bool ?? false,
            created: created, updated: json["updated"]?.double ?? created, sent: json["sent"]?.double)
    }

    static func json(_ threads: [DocCommentThread]) -> JSONValue {
        var documents: [String: [JSONValue]] = [:]
        for thread in threads { documents[thread.documentId, default: []].append(json(thread)) }
        return .object(documents.mapValues { .array($0) })
    }

    static func json(_ thread: DocCommentThread) -> JSONValue {
        var out: [String: JSONValue] = [
            "id": .string(thread.id), "created": .number(thread.created), "updated": .number(thread.updated),
            "resolved": .bool(thread.resolved),
            "anchor": ["quote": .string(thread.anchor.quote), "prefix": .string(thread.anchor.prefix),
                       "suffix": .string(thread.anchor.suffix), "block": .bool(thread.anchor.isBlock)],
            "comments": .array(thread.comments.map { c in
                var comment: [String: JSONValue] = ["id": .string(c.id), "text": .string(c.text), "date": .number(c.date)]
                switch c.author {
                case .person: comment["author"] = .string("person")
                case .model(let name):
                    comment["author"] = .string("model")
                    comment["name"] = .string(name)
                }
                return .object(comment)
            }),
        ]
        if thread.deleted { out["deleted"] = .bool(true) }
        if let sent = thread.sent { out["sent"] = .number(sent) }
        return .object(out)
    }

    /// Two copies of the threads as one: every thread of either; for one in both, every comment of either (by id,
    /// oldest first), the newer copy's resolved state and anchor, and deleted if either deleted it.
    static func merge(_ a: [DocCommentThread], _ b: [DocCommentThread]) -> [DocCommentThread] {
        var out = a
        for theirs in b {
            guard let n = out.firstIndex(where: { $0.id == theirs.id }) else {
                out.append(theirs)
                continue
            }
            let mine = out[n]
            var merged = theirs.updated > mine.updated ? theirs : mine
            let known = Set(mine.comments.map(\.id))
            merged.comments = (mine.comments + theirs.comments.filter { !known.contains($0.id) }).sorted { $0.date < $1.date }
            merged.deleted = mine.deleted || theirs.deleted
            merged.updated = max(mine.updated, theirs.updated)
            merged.sent = [mine.sent, theirs.sent].compactMap { $0 }.max()
            if merged.deleted { merged.comments = [] }
            out[n] = merged
        }
        return out.sorted { $0.created < $1.created }
    }

    /// The chat message that sends a thread to the model: the document by name and id, the passage quoted, the
    /// thread's comments, and its id for the reply.
    static func message(for thread: DocCommentThread, documentTitle: String) -> String {
        let passage = thread.anchor.quote.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        var lines = ["About a comment on the document \u{201C}\(documentTitle)\u{201D} (id: \(thread.documentId)), thread \(thread.id).", ""]
        lines.append(thread.anchor.isBlock ? "On this part:" : "On this passage:")
        lines.append(passage)
        lines.append("")
        let shown = thread.comments.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if shown.count == 1, let only = shown.first {
            lines.append(only.text)
        } else {
            for comment in shown {
                switch comment.author {
                case .person: lines.append("Me: \(comment.text)")
                case .model(let name): lines.append("\(name): \(comment.text)")
                }
            }
        }
        lines.append("")
        lines.append("Act on the comment (if it asks for a change, edit the document with answering: \"\(thread.id)\"), "
            + "then answer in the thread with reply_comment(thread_id: \"\(thread.id)\", text: …).")
        return lines.joined(separator: "\n")
    }
}

/// A chat's comment threads, kept in step with the server: each change is written to the chat (merged with the
/// server's copy first, so a reply the tool wrote meanwhile isn't lost), and a reload merges in what changed there.
@MainActor @Observable final class DocumentComments {
    /// Every thread, deleted ones included (as marks).
    private(set) var all: [DocCommentThread] = []
    /// Why the last save failed, if it did.
    private(set) var error: String?
    @ObservationIgnored weak var chat: ChatController?
    @ObservationIgnored private var saving = false
    @ObservationIgnored private var saveAgain = false

    init(chat: ChatController? = nil) { self.chat = chat }

    /// A document's threads, oldest first, deleted ones left out.
    func threads(for documentId: String) -> [DocCommentThread] {
        all.filter { $0.documentId == documentId && !$0.deleted }
    }

    func thread(_ id: String) -> DocCommentThread? { all.first { $0.id == id && !$0.deleted } }

    /// Takes in the server's copy (from a chat reload), keeping changes not saved yet.
    func load(from value: JSONValue?) {
        let server = DocumentCommentStore.threads(from: value)
        let merged = DocumentCommentStore.merge(all, server)
        if merged != all { all = merged }
    }

    /// Takes a thread the Linda Artifacts tool just changed on the server (its `linda:comment` event, sent when
    /// `reply_comment` adds the model's reply), so the reply shows in the floating thread at once. The threads are
    /// then written again, merged with the server's copy: a write of Linda's that read the server before the
    /// tool's reply landed would otherwise leave the reply out of the stored copy.
    func receive(_ data: JSONValue, chatId: String?) {
        if let chatId, let eventChat = data["chat_id"]?.string, eventChat != chatId { return }
        guard let documentId = data["doc"]?.string, let raw = data["thread"],
              let thread = DocumentCommentStore.thread(from: raw, documentId: documentId) else { return }
        let merged = DocumentCommentStore.merge(all, [thread])
        if merged != all { all = merged }
        save()
    }

    /// Reads the server's copy again (a reply that called `reply_comment` finished; its event may have been missed).
    func reload() async {
        guard let chat, let chatId = chat.chatId, let api = chat.app?.api,
              let record = try? await api.chat(chatId) else { return }
        load(from: record.chat[DocumentCommentStore.chatKey])
    }

    // MARK: Changes

    /// Starts a thread on a passage with the person's first comment.
    @discardableResult
    func add(documentId: String, anchor: DocCommentAnchor, text: String, now: Date = Date()) -> DocCommentThread {
        let time = now.timeIntervalSince1970
        let thread = DocCommentThread(id: DocCommentThread.newId(), documentId: documentId, anchor: anchor,
                                      comments: [DocComment(id: Self.newCommentId(), author: .person, text: text, date: time)],
                                      created: time, updated: time)
        all.append(thread)
        save()
        return thread
    }

    /// Adds a reply to a thread: the person's, or the model's (the Linda Artifacts tool's `reply_comment`). A reply
    /// given an id it already has (the same tool call read twice) isn't added again. Throws when there's no such
    /// thread; a deleted thread takes no replies.
    func reply(threadID: String, text: String, author: DocCommentAuthor, id: String? = nil, now: Date = Date()) throws {
        guard let n = all.firstIndex(where: { $0.id == threadID && !$0.deleted }) else { throw CommentError.noThread(threadID) }
        let commentId = id ?? Self.newCommentId()
        guard !all[n].comments.contains(where: { $0.id == commentId }) else { return }
        let time = now.timeIntervalSince1970
        all[n].comments.append(DocComment(id: commentId, author: author, text: text, date: time))
        // A reply reopens a resolved thread, as in Claude Docs.
        all[n].resolved = false
        all[n].updated = time
        save()
    }

    func setResolved(_ threadID: String, _ resolved: Bool) {
        change(threadID) { $0.resolved = resolved }
    }

    func delete(_ threadID: String) {
        change(threadID) {
            $0.deleted = true
            $0.comments = []
        }
    }

    /// Notes that a thread was sent to the model.
    func markSent(_ threadID: String) {
        change(threadID) { $0.sent = Date().timeIntervalSince1970 }
    }

    private func change(_ threadID: String, _ body: (inout DocCommentThread) -> Void) {
        guard let n = all.firstIndex(where: { $0.id == threadID }) else { return }
        body(&all[n])
        all[n].updated = max(Date().timeIntervalSince1970, all[n].updated + 0.001)
        save()
    }

    enum CommentError: LocalizedError {
        case noThread(String)
        var errorDescription: String? {
            switch self {
            case .noThread(let id): "There's no comment thread \(id)."
            }
        }
    }

    static func newCommentId() -> String { "comment-" + UUID().uuidString.lowercased() }

    // MARK: Sending

    /// Sends a thread to the model as a chat message (with the composer's model), once the panel's edits are saved.
    func send(_ threadID: String, documentTitle: String) async {
        guard let chat, let thread = thread(threadID) else { return }
        let message = DocumentCommentStore.message(for: thread, documentTitle: documentTitle)
        markSent(threadID)
        await chat.liveDocumentEdit?.flush()
        await chat.send(message, attachments: [], model: chat.composer.model, also: chat.composer.also,
                        codeInterpreter: chat.codeInterpreter)
    }

    /// The model writing a reply to the thread now, by name: while the chat streams a reply begun after the thread
    /// was last sent, until a reply from the model lands in the thread. Only the latest thread sent shows it.
    func replying(_ thread: DocCommentThread) -> String? {
        guard let sent = thread.sent, let chat, let id = chat.streamingMessageId, let message = chat.messages[id] else { return nil }
        if let started = message.timestamp, Double(started) < sent - 2 { return nil }
        if let last = thread.comments.last, last.author.isModel, last.date >= sent { return nil }
        if all.contains(where: { $0.id != thread.id && $0.documentId == thread.documentId && ($0.sent ?? 0) > sent }) { return nil }
        let model = message.selectedModelId ?? message.model ?? chat.composer.model
        let name = chat.app?.modelName(model) ?? ""
        return name.isEmpty ? "Linda" : name
    }

    // MARK: Saving

    private func save() {
        Task { await persist() }
    }

    /// Writes the threads to the chat on the server, merged with its copy; one write at a time, the last change
    /// written last.
    func persist() async {
        if saving { saveAgain = true; return }
        saving = true
        defer { saving = false }
        repeat {
            saveAgain = false
            guard let chat, let chatId = chat.chatId, let api = chat.app?.api else { return }
            do {
                let server = DocumentCommentStore.threads(from: try await api.chat(chatId).chat[DocumentCommentStore.chatKey])
                let merged = DocumentCommentStore.merge(all, server)
                try await api.updateChatFields(chatId, [DocumentCommentStore.chatKey: DocumentCommentStore.json(merged)])
                // Changes made here meanwhile are kept.
                all = DocumentCommentStore.merge(all, merged)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        } while saveAgain
    }
}

extension ChatController {
    /// The chat's comment threads on its documents.
    var documentComments: DocumentComments {
        if let comments = documentCommentStore { return comments }
        let comments = DocumentComments(chat: self)
        documentCommentStore = comments
        return comments
    }
}

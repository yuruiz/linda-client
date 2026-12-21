import Foundation
import Testing
@testable import Linda

/// The chat's message tree: which branch shows after a reload, failed sends, questions from tools,
/// and which events belong to the chat.
@MainActor
struct ChatControllerTests {
    private func message(_ id: String, _ parent: String?, _ role: String = "user", children: [String] = [],
                         content: String = "", done: Bool = true, time: Int = 0) -> ChatMessage {
        var m = ChatMessage(id: id, parentId: parent, role: role, content: content, done: done)
        m.childrenIds = children
        m.timestamp = time
        return m
    }

    private func json(_ m: ChatMessage) -> JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(m.id), "role": .string(m.role), "content": .string(m.content), "done": .bool(m.done),
            "childrenIds": .array(m.childrenIds.map { .string($0) }), "timestamp": .number(Double(m.timestamp ?? 0)),
        ]
        object["parentId"] = m.parentId.map { .string($0) } ?? .null
        return .object(object)
    }

    private func record(_ list: [ChatMessage], current: String?) -> ChatRecord {
        var history: [String: JSONValue] = ["messages": .object(Dictionary(uniqueKeysWithValues: list.map { ($0.id, json($0)) }))]
        history["currentId"] = current.map { .string($0) } ?? .null
        return ChatRecord(id: "c", title: "Chat", chat: ["history": .object(history)], pinned: nil, archived: false, runIds: nil)
    }

    /// A chat with one exchange (u1 → r1).
    private func chat() -> (ChatController, AppModel) {
        let app = AppModel()
        let chat = ChatController(app: app)
        chat.seed([message("u1", nil, children: ["r1"], time: 1), message("r1", "u1", "assistant", time: 2)], chatId: "c")
        return (chat, app)
    }

    private func event(_ type: String, _ data: JSONValue, message: String, chat: String = "c") -> JSONValue {
        ["chat_id": .string(chat), "message_id": .string(message), "data": ["type": .string(type), "data": data]]
    }

    // MARK: The turn taken here

    @Test func turnTakenHereStaysWhileServerLagsThenFollowsItsDescendants() {
        let (chat, _) = chat()
        let replyId = chat.showTurn(user: message("u2", "r1"), isNewUserMessage: true, model: "m")
        let u1 = message("u1", nil, children: ["r1"], time: 1)
        let r1 = message("r1", "u1", "assistant", children: ["u2"], time: 2)
        let u2 = message("u2", "r1", children: [replyId], time: 3)
        let reply = message(replyId, "u2", "assistant", content: "Done", time: 4)

        // The reply ended; the server's pointer still says r1.
        chat.applyForTesting(record([u1, r1, u2, reply], current: "r1"))
        #expect(!chat.isStreaming)
        #expect(chat.currentId == replyId)

        // Another device continued from the reply: the newer turns show.
        let u3 = message("u3", replyId, children: ["r3"], time: 5)
        let r3 = message("r3", "u3", "assistant", content: "Later", time: 6)
        var replyWithChild = reply
        replyWithChild.childrenIds = ["u3"]
        chat.applyForTesting(record([u1, r1, u2, replyWithChild, u3, r3], current: "r3"))
        #expect(chat.currentId == "r3")

        // The pin is gone: a later pointer elsewhere is followed too.
        var r1b = r1
        r1b.childrenIds = ["u2", "u4"]
        let u4 = message("u4", "r1", children: ["r4"], time: 7)
        let r4 = message("r4", "u4", "assistant", time: 8)
        chat.applyForTesting(record([u1, r1b, u2, replyWithChild, u3, r3, u4, r4], current: "r4"))
        #expect(chat.currentId == "r4")
    }

    @Test func pinExpiresWhenServerReachesIt() {
        let (chat, _) = chat()
        let replyId = chat.showTurn(user: message("u2", "r1"), isNewUserMessage: true, model: "m")
        let u1 = message("u1", nil, children: ["r1"], time: 1)
        let r1 = message("r1", "u1", "assistant", children: ["u2"], time: 2)
        let u2 = message("u2", "r1", children: [replyId], time: 3)
        let reply = message(replyId, "u2", "assistant", time: 4)
        chat.applyForTesting(record([u1, r1, u2, reply], current: replyId))
        #expect(chat.currentId == replyId)
        // A branch picked on another device (not under the reply) now shows.
        chat.applyForTesting(record([u1, r1, u2, reply], current: "r1"))
        #expect(chat.currentId == "r1")
    }

    @Test func unusablePointerShowsNewestBranch() {
        let (chat, _) = chat()
        let u1 = message("u1", nil, children: ["r1", "r1b"], time: 1)
        let r1 = message("r1", "u1", "assistant", time: 2)
        let r1b = message("r1b", "u1", "assistant", time: 3)
        chat.seed([], chatId: "c")
        chat.applyForTesting(record([u1, r1, r1b], current: "gone"))
        #expect(chat.currentId == "r1b")
        #expect(chat.path.map(\.id) == ["u1", "r1b"])
    }

    // MARK: Damaged trees

    @Test func cycleDoesNotHang() {
        let app = AppModel()
        let chat = ChatController(app: app)
        chat.seed([message("a", "b", children: ["b"]), message("b", "a", "assistant", children: ["a"])], chatId: "c")
        #expect(chat.path.count == 2)
        chat.switchBranch(of: chat.messages["b"]!, by: 0)
        #expect(chat.currentId != nil)
    }

    @Test func switchingBranchSkipsMissingChildren() {
        let app = AppModel()
        let chat = ChatController(app: app)
        chat.seed([message("u1", nil, children: ["r1", "r2"]),
                   message("r1", "u1", "assistant", children: ["u2"]), message("u2", "r1", children: []),
                   message("r2", "u1", "assistant", children: ["missing"])], chatId: "c")
        chat.switchBranch(of: chat.messages["r2"]!, by: 0)
        #expect(chat.currentId == "r2")
        #expect(chat.path.map(\.id) == ["u1", "r2"])
    }

    // MARK: Sending

    /// Opening a chat makes its controller then, not while the chat page is being drawn (which changed
    /// observed state during the view update).
    @Test func openingAChatMakesItsControllerBeforeThePageDraws() {
        let app = AppModel()
        app.selection = .chat("opened-in-a-test")
        #expect(app.loadedController(for: "opened-in-a-test") != nil)
        app.openSubAgents = SubAgentPanelState(parentChatId: "opened-in-a-test", threadId: "thread-in-a-test")
        #expect(app.loadedController(for: "thread-in-a-test") != nil)
        app.openSubAgents = nil
        app.selection = .newChat
    }

    @Test func failedSendRemovesTheLocalTurn() {
        let (chat, _) = chat()
        let user = message("u2", "r1", content: "Hello")
        let replyId = chat.showTurn(user: user, isNewUserMessage: true, model: "m")
        #expect(chat.isStreaming)
        chat.rollBackTurn(user: user, replyId: replyId, isNewUserMessage: true, previousCurrentId: "r1",
                          error: "Model not found")
        #expect(chat.messages["u2"] == nil)
        #expect(chat.messages[replyId] == nil)
        #expect(chat.messages["r1"]?.childrenIds.isEmpty == true)
        #expect(chat.currentId == "r1")
        #expect(!chat.isStreaming)
        #expect(chat.lastError == "Model not found")
        // A reload with the server's pointer is followed again (no pin left on the ghost).
        chat.applyForTesting(record([message("u1", nil, children: ["r1"], time: 1),
                                     message("r1", "u1", "assistant", time: 2)], current: "r1"))
        #expect(chat.path.map(\.id) == ["u1", "r1"])
    }

    @Test func failedRegenerateKeepsTheQuestion() {
        let (chat, _) = chat()
        let user = chat.messages["u1"]!
        let replyId = chat.showTurn(user: user, isNewUserMessage: false, model: "m")
        chat.rollBackTurn(user: user, replyId: replyId, isNewUserMessage: false, previousCurrentId: "r1", error: "x")
        #expect(chat.messages["u1"]?.childrenIds == ["r1"])
        #expect(chat.currentId == "r1")
    }

    @Test func sendWhileStreamingQueues() async {
        let (chat, _) = chat()
        _ = chat.showTurn(user: message("u2", "r1"), isNewUserMessage: true, model: "m")
        await chat.send("Next", attachments: [], model: "m", codeInterpreter: false)
        #expect(chat.queued.map(\.text) == ["Next"])
    }

    @Test func sendNowPutsALocalMessageNextAfterTheServersQueue() {
        func item(_ text: String, _ state: ChatController.Queued.State = .local) -> ChatController.Queued {
            ChatController.Queued(text: text, attachments: [], model: "m", codeInterpreter: false, state: state)
        }
        let queue = [item("On server", .server), item("First"), item("Second"), item("Third")]
        let reordered = ChatController.sendingFirst(queue[3].id, in: queue)
        #expect(reordered?.map(\.text) == ["On server", "Third", "First", "Second"])
        // Already next: unchanged.
        #expect(ChatController.sendingFirst(queue[1].id, in: queue)?.map(\.text) == queue.map(\.text))
        // Not waiting here: nothing to reorder.
        #expect(ChatController.sendingFirst(queue[0].id, in: queue) == nil)
        #expect(ChatController.sendingFirst(UUID(), in: queue) == nil)
    }

    @Test func stopForSendNowDoesNotHoldTheQueue() async {
        let (chat, _) = chat()
        _ = chat.showTurn(user: message("u2", "r1"), isNewUserMessage: true, model: "m")
        chat.enqueue("Later", attachments: [], model: "m", codeInterpreter: false)
        await chat.stop(holdingQueue: false)
        #expect(!chat.queueHeld)
        _ = chat.showTurn(user: message("u3", "r1"), isNewUserMessage: true, model: "m")
        await chat.stop()
        #expect(chat.queueHeld == chat.queued.contains { $0.state == .local })
    }

    @Test func replyWaitingForApprovalKeepsTheQueue() async throws {
        let (chat, _) = chat()
        let replyId = chat.showTurn(user: message("u2", "r1"), isNewUserMessage: true, model: "m")
        chat.handle(event("chat:completion", ["output": [["type": "function_call", "call_id": "x", "name": "t",
                                                          "status": "pending", "arguments": "{}"]]], message: replyId))
        chat.enqueue("Later", attachments: [], model: "m", codeInterpreter: false)
        chat.handle(event("chat:active", ["active": false], message: replyId))
        try await Task.sleep(for: .milliseconds(200))
        #expect(chat.queued.count == 1)
    }

    // MARK: Streaming and reloads

    @Test func snapshotBehindTheStreamDoesNotReplaceIt() {
        let (chat, _) = chat()
        let replyId = chat.showTurn(user: message("u2", "r1"), isNewUserMessage: true, model: "m")
        chat.handle(event("chat:completion", ["content": "Hello world"], message: replyId))
        let u1 = message("u1", nil, children: ["r1"], time: 1)
        let r1 = message("r1", "u1", "assistant", children: ["u2"], time: 2)
        let u2 = message("u2", "r1", children: [replyId], time: 3)
        chat.applyForTesting(record([u1, r1, u2, message(replyId, "u2", "assistant", content: "Hello", done: false)],
                                    current: replyId))
        #expect(chat.messages[replyId]?.content == "Hello world")
        chat.applyForTesting(record([u1, r1, u2, message(replyId, "u2", "assistant", content: "Hello world, and more",
                                                         done: false)], current: replyId))
        #expect(chat.messages[replyId]?.content == "Hello world, and more")
        chat.applyForTesting(record([u1, r1, u2, message(replyId, "u2", "assistant", content: "Final")], current: replyId))
        #expect(chat.messages[replyId]?.content == "Final")
        #expect(!chat.isStreaming)
    }

    // MARK: Events

    @Test func eventsForAnotherChatWithTheSameMessageAreIgnored() {
        let (chat, _) = chat()
        chat.handle(event("chat:message:delta", ["content": "elsewhere"], message: "r1", chat: "clone"))
        #expect(chat.messages["r1"]?.content == "")
        #expect(!chat.owns(event("status", [:], message: "r1", chat: "clone")))
        chat.handle(event("chat:message:delta", ["content": "here"], message: "r1"))
        #expect(chat.messages["r1"]?.content == "here")
    }

    // MARK: Questions

    @Test func questionsQueueInsteadOfDenyingEachOther() async {
        let (chat, _) = chat()
        var answers: [String: JSONValue] = [:]
        _ = chat.ask(event("confirmation", ["title": "First", "interaction_id": "i1"], message: "r1")) { answers["first"] = $0 }
        _ = chat.ask(event("confirmation", ["title": "Second", "interaction_id": "i2"], message: "r1")) { answers["second"] = $0 }
        _ = chat.ask(event("confirmation", ["title": "Third", "interaction_id": "i3"], message: "r1")) { answers["third"] = $0 }
        #expect(answers.isEmpty)
        #expect(chat.pendingQuestion?.title == "First")

        chat.answer(true)
        #expect(answers["first"] == true)
        #expect(chat.pendingQuestion?.title == "Second")

        // Answered elsewhere: the second goes away without an answer from here.
        chat.handle(event("request:interaction:done", ["interaction_id": "i2"], message: "r1"))
        #expect(chat.pendingQuestion?.title == "Third")
        #expect(answers["second"] == nil)
    }

    @Test func stopDeniesEveryQuestionOfTheReply() async {
        let (chat, _) = chat()
        let replyId = chat.showTurn(user: message("u2", "r1"), isNewUserMessage: true, model: "m")
        var answers: [JSONValue] = []
        _ = chat.ask(event("confirmation", ["title": "A"], message: replyId)) { answers.append($0) }
        _ = chat.ask(event("confirmation", ["title": "B"], message: replyId)) { answers.append($0) }
        await chat.stop()
        #expect(answers == [false, false])
        #expect(chat.pendingQuestion == nil)
    }

    /// After Stop, what the server still sends about the chat (its title, the reply's follow-ups) is taken, as in the
    /// web app; only the reply's own text and steps are ignored.
    @Test func titleAndFollowUpsAfterStopAreKept() async {
        let (chat, _) = chat()
        let replyId = chat.showTurn(user: message("u2", "r1"), isNewUserMessage: true, model: "m")
        await chat.stop()
        chat.handle(event("chat:completion", ["content": "late text"], message: replyId))
        chat.handle(event("chat:title", "Trip plan", message: replyId))
        chat.handle(event("chat:message:follow_ups", ["follow_ups": ["More?"]], message: replyId))
        #expect(chat.title == "Trip plan")
        #expect(chat.messages[replyId]?.followUps == ["More?"])
        #expect(chat.messages[replyId]?.content != "late text")
    }

    /// A new chat's first message getting its id after you've gone elsewhere doesn't take you back to it.
    @Test func aNewChatSavedAfterYouLeftDoesntPullYouBack() {
        let app = AppModel()
        let draft = app.draft!
        app.selection = .chat("somewhere-else")
        draft.seed([], chatId: "saved-later")
        app.register(draft)
        #expect(app.selection == .chat("somewhere-else"))
        #expect(app.draft !== draft)
        #expect(app.loadedController(for: "saved-later") === draft)
        app.selection = .newChat
    }

    /// "No machine" picked for a chat elsewhere (the server's machine_id is null) is applied here too, so this
    /// device stops sending the machine it had.
    @Test func noMachinePickedElsewhereIsApplied() {
        let (chat, _) = chat()
        chat.machineId = "box"
        var history: [String: JSONValue] = ["messages": [:]]
        history["currentId"] = .null
        chat.applyForTesting(ChatRecord(id: "c", title: "Chat", chat: ["machine_id": .null, "history": .object(history)],
                                        pinned: nil, archived: false, runIds: nil))
        #expect(chat.machineId == nil)
    }

    /// The split's new chat gets the events for its first reply that come before the server returns its id.
    @Test func theSplitsNewChatGetsItsFirstReplysEvents() {
        let app = AppModel()
        let split = ChatController(app: app)
        app.splitDraft = split
        let replyId = split.showTurn(user: message("u", nil), isNewUserMessage: true, model: "m")
        app.socket.onEvent?(["message_id": .string(replyId), "data": ["type": "chat:completion", "data": ["content": "Hello"]]])
        #expect(split.messages[replyId]?.content == "Hello")
        app.splitDraft = nil
    }

    /// Regenerate in a column of a question asked of several models asks that column's model, as Open WebUI's
    /// regenerateResponse does (`currentModels[message.modelIdx] ?? message.model`).
    @Test func regenerateInAColumnAsksThatColumnsModel() {
        var question = message("u", nil); question.models = ["a", "b"]
        var replyB = message("rb", "u", "assistant"); replyB.model = "b"; replyB.modelIdx = 1
        #expect(ChatController.regenerateModel(reply: replyB, question: question, current: ["a", "b"]) == "b")
        // A column past the models picked now keeps its own model.
        var replyC = message("rc", "u", "assistant"); replyC.model = "c"; replyC.modelIdx = 2
        #expect(ChatController.regenerateModel(reply: replyC, question: question, current: ["a", "b"]) == "c")
        // One model picked now, or a one-model question: the model picked.
        #expect(ChatController.regenerateModel(reply: replyB, question: question, current: ["a"]) == "a")
        #expect(ChatController.regenerateModel(reply: replyB, question: message("u1", nil), current: ["x", "y"]) == "x")
    }

    /// A reload while a question asked of two models streams keeps the other model's reply as it streams: the
    /// server's older copy doesn't replace what already arrived.
    @Test func aReloadKeepsTheOtherModelsStreamingReply() {
        let (chat, _) = chat()
        let replies = [ChatController.TurnReply(model: "a", id: "ra", modelIdx: 0),
                       ChatController.TurnReply(model: "b", id: "rb", modelIdx: 1)]
        chat.showReplies(user: message("u2", "r1"), isNewUserMessage: true, replies: replies)
        chat.handle(event("chat:completion", ["content": "Hello world"], message: "ra"))
        chat.handle(event("chat:completion", ["content": "Bonjour le monde"], message: "rb"))
        let u1 = message("u1", nil, children: ["r1"], time: 1)
        let r1 = message("r1", "u1", "assistant", children: ["u2"], time: 2)
        let u2 = message("u2", "r1", children: ["ra", "rb"], time: 3)
        chat.applyForTesting(record([u1, r1, u2, message("ra", "u2", "assistant", content: "Hello", done: false),
                                     message("rb", "u2", "assistant", content: "Bon", done: false)], current: "rb"))
        #expect(chat.messages["ra"]?.content == "Hello world")
        #expect(chat.messages["ra"]?.done == false)
    }

    /// Closing the split while its new chat's first message is on its way: that chat still gets its events.
    @Test func aClosedSplitsNewChatStillGetsItsFirstReplysEvents() {
        let app = AppModel()
        app.openSubAgents = .splitNew
        let split = ChatController(app: app)
        app.splitDraft = split
        let replyId = split.showTurn(user: message("u", nil), isNewUserMessage: true, model: "m")
        app.openSubAgents = nil
        app.socket.onEvent?(["message_id": .string(replyId), "data": ["type": "chat:completion", "data": ["content": "Hello"]]])
        #expect(split.messages[replyId]?.content == "Hello")
    }

    /// A chat opened beside the current one in split view counts as open: it's marked read.
    @Test func aChatOpenedInSplitViewIsRead() {
        let app = AppModel()
        app.openSubAgents = .split("beside")
        #expect(app.readMarks["beside"] != nil)
        #expect(app.isOpen("beside"))
        // Leaving it marks it read again, as leaving the main column does.
        let opened = app.readMarks["beside"]
        app.openSubAgents = nil
        #expect(app.readMarks["beside"] != nil && app.readMarks["beside"]! >= opened!)
    }

    /// A turn asked of several models sends every model's own tools and default filters, as Chat.svelte merges
    /// them across the selected models; only the first model's went.
    @Test func everyAskedModelsToolsAndFiltersGo() {
        let app = AppModel()
        var a = AIModel(id: "a", name: "A")
        a.toolIds = ["calc"]
        var b = AIModel(id: "b", name: "B")
        b.toolIds = ["weather"]
        b.filters = [ModelFilter(id: "clean", name: "Clean", description: "", hasUserValves: false)]
        b.defaultFilterIds = ["clean"]
        app.setModelsForTesting([a, b])
        let chat = ChatController(app: app)
        #expect(chat.activeToolIds(models: ["a", "b"]).isSuperset(of: ["calc", "weather"]))
        #expect(chat.activeFilterIds(models: ["a", "b"]) == ["clean"])
    }

    /// A new chat started in a folder that runs on its own machine uses that machine, as the web app does; the
    /// last machine picked elsewhere made the server refuse the first message ("Chats in this folder run on its machine").
    @Test func aNewChatInAFolderUsesTheFoldersMachine() throws {
        let folder = try JSONDecoder().decode(ChatFolder.self, from: Data(#"{"id":"f","name":"Ops","is_expanded":false,"created_at":0,"updated_at":0,"machine_id":"box-b"}"#.utf8))
        #expect(folder.machineId == "box-b")
        let app = AppModel()
        app.setFoldersForTesting([folder])
        let chat = ChatController(app: app)
        chat.machineId = "box-a"
        chat.newChatFolderId = "f"
        #expect(chat.machineId == "box-b")
    }

    @Test func newChatDefaultsAreLocalAndEachCanBeTurnedOff() {
        let d = UserDefaults.standard
        let keys = ["webSearchDefault", "imageGenerationDefault", "codeInterpreterDefault"]
        let saved = keys.map { d.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { d.set(value, forKey: key) } }
        for key in keys { d.removeObject(forKey: key) }

        let app = AppModel()
        let draft = app.draft!
        #expect(draft.webSearch && draft.imageGeneration && draft.codeInterpreter)
        app.userSettings.defaults = ["webSearch": "never"]
        #expect(!draft.webSearch)
        app.userSettings.defaults = ["webSearch": "always"]
        #expect(draft.webSearch)
        let sent = ChatController(app: app)
        _ = sent.showTurn(user: message("u", nil), isNewUserMessage: true, model: "a")
        draft.imageGeneration = true
        app.imageGenerationDefault = false
        #expect(draft.imageGeneration)
        app.newChat()
        #expect(app.draft.webSearch && !app.draft.imageGeneration && app.draft.codeInterpreter)
        app.webSearchDefault = false
        app.codeInterpreterDefault = false
        #expect(sent.webSearch && sent.imageGeneration && sent.codeInterpreter)
        #expect(app.userSettings.unsavedKeys.isEmpty)
        let reopened = AppModel()
        reopened.userSettings.defaults = ["webSearch": "always"]
        #expect(!reopened.draft.webSearch && !reopened.draft.imageGeneration && !reopened.draft.codeInterpreter)
        reopened.draft.codeInterpreter = true
        reopened.draft.webSearch = true
        #expect(reopened.draft.codeInterpreter && reopened.draft.webSearch)
        reopened.newChat()
        #expect(!reopened.draft.codeInterpreter && !reopened.draft.webSearch)
    }

    @Test func existingChatKeepsItsSwitchesIncludingInterpreter() {
        let app = AppModel()
        let id = UUID().uuidString
        defer { UserDefaults.standard.removeObject(forKey: "chat.tools." + id) }
        let existing = ChatController(app: app, chatId: id)
        #expect(!existing.webSearch && !existing.imageGeneration && !existing.codeInterpreter)
        let old = #"{"webSearch":false,"imageGeneration":true,"toolIds":[],"toolsOff":[],"filterIds":[]}"#
        UserDefaults.standard.set(Data(old.utf8), forKey: "chat.tools." + id)
        app.userSettings.defaults = ["webSearch": "always"]
        let chat = ChatController(app: app, chatId: id)
        #expect(!chat.webSearch && chat.imageGeneration && !chat.codeInterpreter)
        chat.codeInterpreter = true
        chat.imageGeneration = false
        let reopened = ChatController(app: app, chatId: id)
        #expect(!reopened.webSearch && !reopened.imageGeneration && reopened.codeInterpreter)
        reopened.codeInterpreter = false
        #expect(ChatTools.load(id)?.codeInterpreter == false)
    }
}

import Foundation
import Testing
@testable import Linda

/// What a turn sends to Open WebUI: the history, background tasks, files and prompt variables, plus
/// the version arrows and `chat:completion` events, checked against the web app's behavior.
@MainActor
struct ChatRequestTests {
    private func message(_ id: String, _ parent: String?, _ role: String = "user", children: [String] = [],
                         content: String = "", time: Int = 0) -> ChatMessage {
        var m = ChatMessage(id: id, parentId: parent, role: role, content: content)
        m.childrenIds = children
        m.timestamp = time
        return m
    }

    // MARK: Features

    /// Open WebUI gives the model generate_image only when `features.image_generation` is on, as the web
    /// app's Image button sets it; off, the key is left out as the web app does.
    @Test func imageGenerationFeature() {
        let on = ChatController.features(codeInterpreter: false, webSearch: true, imageGeneration: true, memory: false)
        #expect(on["image_generation"]?.bool == true)
        #expect(on["web_search"]?.bool == true)
        #expect(on["memory"] == nil)
        let off = ChatController.features(codeInterpreter: true, webSearch: false, imageGeneration: false, memory: true)
        #expect(off["image_generation"] == nil)
        #expect(off["memory"]?.bool == true)
        #expect(off["voice"] == nil)
        // A voice-mode turn says so, so the server adds the admin's voice-mode prompt (short, speakable replies).
        let voice = ChatController.features(codeInterpreter: false, webSearch: false, imageGeneration: false, memory: false, voice: true)
        #expect(voice["voice"]?.bool == true)
    }

    /// The switch is kept per chat, and switches saved before it existed read as off.
    @Test func imageGenerationSwitchSaved() throws {
        let old = #"{"webSearch":true,"toolIds":[],"toolsOff":[],"filterIds":[]}"#
        let decoded = try JSONDecoder().decode(ChatTools.self, from: Data(old.utf8))
        #expect(decoded.imageGeneration == nil)
        var tools = decoded
        tools.imageGeneration = true
        let again = try JSONDecoder().decode(ChatTools.self, from: JSONEncoder().encode(tools))
        #expect(again.imageGeneration == true)
    }

    @Test func chatToolsRespectOverridesAndCapabilitiesInEveryRequest() throws {
        let app = AppModel()
        let api = APIClient(baseURL: URL(string: "https://stub.linda.test")!, token: "t")
        let unrestricted = try #require(api.model(from: ["id": "a", "info": ["meta": [
            "defaultFeatureIds": ["web_search", "image_generation", "code_interpreter"]
        ]]]))
        let restricted = try #require(api.model(from: ["id": "b", "info": ["meta": ["capabilities": [
            "web_search": false, "image_generation": false, "code_interpreter": false
        ]]]]))
        app.setModelsForTesting([unrestricted, restricted])
        app.setConfigForTesting(ServerConfig(features: ["enable_web_search": true, "enable_image_generation": true]))
        app.userSettings.defaults = ["webSearch": "always"]
        app.newChat()
        let chat = app.draft!
        chat.machineId = nil
        chat.composer.model = "a" // Quick Ask sets its own model before any view appears.
        func features(_ models: [String]) -> JSONValue? {
            chat.completionBody(user: message("u", nil), replies: ChatController.turnReplies(models: models),
                                history: [], codeInterpreter: chat.codeInterpreter, files: [], branch: [])["features"]
        }
        chat.webSearch = true
        chat.imageGeneration = true
        chat.codeInterpreter = true
        let on = features(["a"])
        #expect(on?["web_search"]?.bool == true && on?["image_generation"]?.bool == true && on?["code_interpreter"]?.bool == true)
        let mixed = features(["a", "b"])
        #expect(mixed?["web_search"]?.bool == false && mixed?["image_generation"] == nil && mixed?["code_interpreter"]?.bool == false)
        // Regeneration can replace a column with a model absent from the question's saved list.
        var original = message("u", nil)
        original.models = ["a", "c"]
        let regenerated = chat.completionBody(user: original, replies: ChatController.turnReplies(models: ["b"]),
                                              history: [], codeInterpreter: true, files: [], branch: [])
        #expect(regenerated["features"] == mixed)
        chat.machineId = "machine"
        let machine = features(["a"])
        #expect(machine?["code_interpreter"]?.bool == false && machine?["web_search"]?.bool == true)
        chat.machineId = nil
        #expect(features(["a"]) == on)
        chat.webSearch = false
        chat.imageGeneration = false
        chat.codeInterpreter = false
        chat.composer.model = "b"
        #expect(features([chat.composer.model]) == mixed)
        chat.composer.model = "a"
        #expect(features([chat.composer.model]) == mixed)
        let queued = chat.completionBody(user: message("u", nil), replies: ChatController.turnReplies(models: ["a"]),
                                         history: [], codeInterpreter: true, files: [], branch: [])
        #expect(queued["features"] == mixed)
        chat.webSearch = true
        chat.imageGeneration = true
        chat.codeInterpreter = true
        app.setConfigForTesting(ServerConfig(features: ["enable_web_search": false, "enable_image_generation": false,
                                                       "enable_code_interpreter": false]))
        #expect(features(["a"]) == mixed)
    }

    // MARK: History

    @Test func historyIsTheStoredBranch() {
        let app = AppModel()
        let chat = ChatController(app: app)
        // u1 → r1 (stored text with output items), and an edited question u2b beside u2.
        var r1 = message("r1", "u1", "assistant", children: ["u2", "u2b"], content: "First answer, including everything.", time: 2)
        r1.output = [
            ["type": "message", "content": [["type": "output_text", "text": "First answer, includin"]]],
            ["type": "message", "content": [["type": "output_text", "text": "g everything."]]],
        ]
        chat.seed([
            message("u1", nil, children: ["r1"], content: "Question one", time: 1), r1,
            message("u2", "r1", children: ["r2"], content: "Old question", time: 3),
            message("r2", "u2", "assistant", content: "Old answer", time: 4),
            message("u2b", "r1", children: ["r2b"], content: "Edited question", time: 5),
            message("r2b", "u2b", "assistant", children: ["empty"], content: "New answer", time: 6),
            message("empty", "r2b", "assistant", content: "  ", time: 7),
        ], chatId: "c")
        chat.switchBranch(of: chat.messages["u2"]!, by: 1)
        let sent = ChatController.requestMessages(branch: chat.path)

        #expect(sent.map { $0["role"]?.string } == ["user", "assistant", "user", "assistant"])
        #expect(sent.map { $0["content"]?.string } == ["Question one", "First answer, including everything.",
                                                      "Edited question", "New answer"])
        // A reply's output items go along, as the web app sends them.
        #expect(sent[1]["output"]?.array?.count == 2)
        #expect(sent[3]["output"] == nil)
    }

    /// Context compaction needs the ids and summaries Chat.svelte sends: the server records its checkpoint
    /// by the first kept message's id, and starts the next prompt from the latest `contextSummary` in
    /// `messages`. Replies sent as output items go without them, as in the web app.
    @Test func historyCarriesIdsAndContextSummary() {
        let app = AppModel()
        let chat = ChatController(app: app)
        var r1 = message("r1", "u1", "assistant", children: ["u2"], content: "Tool answer", time: 2)
        r1.output = [["type": "message", "content": [["type": "output_text", "text": "Tool answer"]]]]
        var u2 = message("u2", "r1", children: ["r2"], content: "Second", time: 3)
        u2.contextSummary = "Earlier: the first question"
        chat.seed([
            message("u1", nil, children: ["r1"], content: "First", time: 1), r1, u2,
            message("r2", "u2", "assistant", content: "Plain answer", time: 4),
        ], chatId: "c")
        let sent = ChatController.requestMessages(branch: chat.path)

        #expect(sent.map { $0["id"]?.string } == ["u1", nil, "u2", "r2"])
        #expect(sent.map { $0["contextSummary"]?.string } == [nil, nil, "Earlier: the first question", nil])
    }

    // MARK: Background tasks

    @Test func titleAndTagsOnlyForTheFirstExchange() {
        let u1 = message("u1", nil)
        let r1 = message("r1", "u1", "assistant")
        let u2 = message("u2", "r1")
        #expect(ChatController.isFirstExchange(chatId: nil, turn: [u1]))
        #expect(ChatController.isFirstExchange(chatId: "c", turn: [u1]))
        #expect(!ChatController.isFirstExchange(chatId: "c", turn: [u1, r1, u2]))
        // The first turn after the point a chat was forked from gets a title too, as the web's branchPointMessageId.
        #expect(ChatController.isFirstExchange(chatId: "c", turn: [u1, r1, u2], branchPoint: "r1"))

        let later = ChatController.backgroundTasks(firstExchange: false, titleAuto: true, autoTags: true, followUps: true)
        #expect(later["title_generation"] == nil)
        #expect(later["tags_generation"] == nil)
        #expect(later["follow_up_generation"] == .bool(true))
        let first = ChatController.backgroundTasks(firstExchange: true, titleAuto: true, autoTags: false, followUps: false)
        #expect(first["title_generation"] == .bool(true))
        #expect(first["tags_generation"] == .bool(false))
    }

    // MARK: Files

    @Test func picturesStayOutOfTheTopLevelFiles() {
        let files: [JSONValue] = [
            ["type": "file", "id": "a", "content_type": "image/png"],
            ["type": "image", "id": "b"],
            ["type": "file", "id": "c", "content_type": "image/svg+xml"],
            ["type": "file", "id": "d", "content_type": "application/pdf"],
            ["type": "collection", "id": "e"],
        ]
        #expect(ChatController.retrievalFiles(files).compactMap { $0["id"]?.string } == ["c", "d", "e"])
    }

    /// As the web app's chatFiles: the files attached earlier in the branch go with every turn, so the server
    /// keeps offering its chat-file tools and keeps them in the chat's stored files.
    @Test func earlierAttachmentsGoWithEveryTurn() {
        let pdf: JSONValue = ["type": "file", "id": "pdf", "content_type": "application/pdf"]
        let photo: JSONValue = ["type": "file", "id": "img", "content_type": "image/png"]
        let csv: JSONValue = ["type": "file", "id": "csv", "content_type": "text/csv"]
        let branch = [ChatMessage(id: "u1", parentId: nil, role: "user", content: "Read this", files: [pdf, photo]),
                      ChatMessage(id: "r1", parentId: "u1", role: "assistant", content: "Done", done: true)]
        #expect(ChatController.requestFiles(branch: branch, current: []).compactMap { $0["id"]?.string } == ["pdf"])
        #expect(ChatController.requestFiles(branch: branch, current: [csv, pdf]).compactMap { $0["id"]?.string } == ["pdf", "csv"])
        // Only the kinds the web sends again: a machine's files aren't uploaded to it again each turn.
        let onMachine: JSONValue = ["type": "filesystem", "id": "fs"]
        let note: JSONValue = ["type": "note", "id": "n1"]
        let earlier = [ChatMessage(id: "u1", parentId: nil, role: "user", content: "Look", files: [onMachine, note])]
        #expect(ChatController.requestFiles(branch: earlier, current: []).compactMap { $0["id"]?.string } == ["n1"])
    }

    /// A chat's own Chat Controls (saved as chat.params by the web app) go over the person's settings, as
    /// Chat.svelte sends them, and its system prompt comes first.
    @Test func aChatsOwnParamsAndSystemPromptAreSent() {
        let settings: [String: JSONValue] = ["temperature": .number(0.7), "top_p": .number(0.9), "model_controls": ["m": ["x": "a"]]]
        let chat: [String: JSONValue] = ["temperature": .number(0.2), "top_p": .null, "system": "Talk like a pirate", "note_id": "n1"]
        let p = ChatController.requestParams(settings: settings, chat: chat)
        #expect(p["temperature"]?.double == 0.2 && p["top_p"]?.double == 0.9)
        #expect(p["model_controls"]?["m"]?["x"]?.string == "a" && p["note_id"] == nil && p["system"] == nil)
        #expect(ChatController.systemPrompt(settings: "Be brief", chat: chat) == "Talk like a pirate")
        #expect(ChatController.systemPrompt(settings: "Be brief", chat: [:]) == "Be brief")
        #expect(ChatController.systemPrompt(settings: "Be brief", chat: ["system": ""]) == "Be brief")
    }

    // MARK: Variables

    @Test func promptVariablesAsTheWebAppFillsThem() {
        let date = Date(timeIntervalSince1970: 1_765_929_600)   // 2025-12-17 00:00:00 UTC, a Wednesday
        let utc = TimeZone(identifier: "GMT")!
        let vars = ChatController.promptVariables(name: "Ada", email: "", now: date, timeZone: utc,
                                                  locale: Locale(identifier: "en_AU"))
        #expect(vars["{{USER_NAME}}"] == .string("Ada"))
        #expect(vars["{{USER_EMAIL}}"] == .string("Unknown"))
        #expect(vars["{{USER_LOCATION}}"] == .string("Unknown"))
        #expect(vars["{{CURRENT_DATE}}"] == .string("2025-12-17"))
        #expect(vars["{{CURRENT_TIME}}"] == .string("00:00:00"))
        #expect(vars["{{CURRENT_DATETIME}}"] == .string("2025-12-17 00:00:00"))
        #expect(vars["{{CURRENT_WEEKDAY}}"] == .string("Wednesday"))
        #expect(vars["{{CURRENT_TIMEZONE}}"] == .string("GMT"))
        #expect(vars["{{USER_LANGUAGE}}"] == .string("en-AU"))
    }

    // MARK: Versions

    @Test func versionArrowsStopAtTheEnds() {
        let app = AppModel()
        let chat = ChatController(app: app)
        chat.seed([message("u1", nil, children: ["r1", "r2"]),
                   message("r1", "u1", "assistant"), message("r2", "u1", "assistant")], chatId: "c")
        chat.switchBranch(of: chat.messages["r2"]!, by: -1)
        #expect(chat.currentId == "r1")
        chat.switchBranch(of: chat.messages["r1"]!, by: -1)
        #expect(chat.currentId == "r1")
        chat.switchBranch(of: chat.messages["r1"]!, by: 1)
        #expect(chat.currentId == "r2")
        chat.switchBranch(of: chat.messages["r2"]!, by: 1)
        #expect(chat.currentId == "r2")
    }

    // MARK: chat:completion

    @Test func completionChoicesFillTheReply() {
        var reply = message("r", "u", "assistant")
        reply.applyCompletion(["choices": [["message": ["content": "Whole answer"]]]])
        #expect(reply.text == "Whole answer")

        var streamed = message("s", "u", "assistant")
        streamed.applyCompletion(["choices": [["delta": ["content": "\n"]]]])
        streamed.applyCompletion(["choices": [["delta": ["content": "Hel"]]]])
        streamed.applyCompletion(["choices": [["delta": ["content": "lo"]]]])
        #expect(streamed.content == "Hello")
    }

    @Test func completionKeepsTheFirstSourcesAndThePickedModel() {
        var reply = message("r", "u", "assistant")
        reply.applyCompletion(["sources": [["source": ["name": "A"]]], "selected_model_id": "llama"])
        reply.applyCompletion(["sources": [["source": ["name": "B"]]]])
        #expect(reply.sourceNames == ["A"])
        #expect(reply.selectedModelId == "llama")
    }

    /// What an Action returns for a reply written as output items goes into its last message item, with the old
    /// text kept as originalContent, as Chat.svelte's chatActionHandler saves it; text alone was put back from
    /// the output items on reload.
    @Test func anActionsTextGoesIntoTheReplysOutputItems() throws {
        let stored: JSONValue = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"r1":{"id":"r1","role":"assistant","content":"Old","output":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Old"}]}]},
         "q1":{"id":"q1","role":"user","content":"Hi"}}
        """#.utf8))
        let returned: [JSONValue] = [["id": "r1", "content": "New"], ["id": "q1", "content": "Hi"]]
        let changed = ChatController.actionEdits(stored: stored, returned: returned)
        #expect(Array(changed.keys) == ["r1"])
        #expect(changed["r1"]?["originalContent"]?.string == "Old")
        #expect(changed["r1"]?["content"]?.string == "New")
        #expect(ChatEdits.outputText(changed["r1"]?["output"]?.array ?? []) == "New")
    }

    /// A stop sequence typed in the web's Chat Controls is saved as text; it goes out split on commas with its
    /// escapes read, as Chat.svelte's getStopTokens sends it.
    @Test func aChatsStopTextIsSentAsTokens() {
        let params = ChatController.requestParams(settings: [:], chat: ["stop": .string(#"\n, END"#)])
        #expect(params["stop"] == .array([.string("\n"), .string("END")]))
        let list = ChatController.requestParams(settings: ["stop": .array([.string("###")])], chat: [:])
        #expect(list["stop"] == .array([.string("###")]))
        // A list (as Settings saves it) has each sequence's escapes read too, as the web's getStopTokens.
        let escaped = ChatController.requestParams(settings: ["stop": .array([.string(#"\n"#), .string("END")])], chat: [:])
        #expect(escaped["stop"] == .array([.string("\n"), .string("END")]))
    }
}

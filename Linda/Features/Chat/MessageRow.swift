import SwiftUI

struct MessageRow: View {
    @Environment(AppModel.self) private var app
    @Environment(Look.self) private var look
    @Environment(\.colorScheme) private var colorScheme
    #if DEBUG
    @State private var hovering = ProcessInfo.processInfo.environment["LINDA_HOVER"] != nil
    @State private var bubbleHovering = ProcessInfo.processInfo.environment["LINDA_HOVER"] != nil
    #else
    @State private var hovering = false
    @State private var bubbleHovering = false
    #endif
    @State private var actionsHovering = false
    /// The action rows stay a moment after the pointer leaves the message, so it can reach them (the question's
    /// row hangs below the bubble, past the message's edge).
    @State private var lingering = false
    @State private var hoverExits = 0
    @State private var confirmingDelete = false
    @State private var isEditing = false
    @State private var editText = ""
    /// The skills the message mentions, as chips above the in-place editor; they go back in when it's sent.
    @State private var editMentions: [SkillMention] = []
    /// The reply being rewritten in place (Save, or Save As Copy as a new version).
    @State private var isEditingReply = false
    @State private var replyEditText = ""
    /// This reply, alone, in the reader sheet.
    @State private var reading = false
    /// A prompt a Rich UI embed asked to send, waiting for the person's yes.
    @State private var embedPrompt: String?
    /// The rating form under the reply, open after a thumb is given, as in Open WebUI.
    @State private var ratingForm = false
    /// In a column of replies side by side: the header names the model, and the details go under the buttons.
    @Environment(\.inReplyColumn) private var inReplyColumn
    let message: ChatMessage
    let chat: ChatController
    let composer: ComposerState
    let speech: SpeechPlayer
    /// Whether this is the newest message on the visible branch, and its version among its siblings.
    /// Passed in so the row doesn't read the chat's tree, which changes on every streamed delta;
    /// left out, the row reads them from the chat.
    var latest: Bool? = nil
    var branch: (index: Int, count: Int)? = nil

    init(message: ChatMessage, chat: ChatController, composer: ComposerState, speech: SpeechPlayer,
         isLatest: Bool? = nil, branch: (index: Int, count: Int)? = nil) {
        self.message = message
        self.chat = chat
        self.composer = composer
        self.speech = speech
        self.latest = isLatest
        self.branch = branch
    }

    var body: some View {
        Group {
            switch message.serverKind {
            case .subAgent: SubAgentReportView(content: message.content)
            case .process: ProcessReportView(content: message.content)
            case .timer: TimerMessageView(content: message.content)
            case .chatNote: ChatNoteView(content: message.content)
            case nil: if message.isUser { userBubble } else { reply }
            }
        }
        .onHover { inside in
            hovering = inside
            hoverExits += 1
            guard !inside else { lingering = false; return }
            lingering = true
            let exit = hoverExits
            Task {
                try? await Task.sleep(for: .milliseconds(800))
                if exit == hoverExits { lingering = false }
            }
        }
        .uiTestContainer("message.\(message.role).\(message.id)")
        .sheet(isPresented: $reading) {
            ReaderView(reply: message, in: chat, scheme: colorScheme, modelName: { app.modelName($0) })
        }
        #if DEBUG
        // Screenshot hook: LINDA_READER opens the latest reply in Reader.
        .task {
            if ProcessInfo.processInfo.environment["LINDA_READER"] != nil, !message.isUser, isLatest, message.done {
                try? await Task.sleep(for: .seconds(1))
                reading = true
            }
        }
        #endif
        .confirmationDialog("Send this message?", isPresented: Binding(get: { embedPrompt != nil }, set: { if !$0 { embedPrompt = nil } }),
                            presenting: embedPrompt) { prompt in
            Button("Send") { sendPrompt(prompt) }
        } message: { prompt in
            Text("A plugin's embed in this reply wants to send:\n\n\(prompt)")
        }
        .confirmationDialog("Delete this message?", isPresented: $confirmingDelete) {
            Button("Delete", role: .destructive) { Task { await chat.deleteMessage(message) } }
        } message: {
            Text(message.isUser ? "Its reply is deleted too." : "This can't be undone.")
        }
    }

    private var sentDate: Date? { message.timestamp.map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    private var citations: [Citation] { Citation.from(message.sources) }

    /// The reply marks its claims with Open WebUI citations like [1], which show as inline pills.
    private static func citesInline(_ text: String) -> Bool {
        text.range(of: #"\[\d+(#[^\]\s,]+)?[\],]"#, options: .regularExpression) != nil
    }

    /// Links in a reply open only on the web or in Mail: a model's link can't launch an app,
    /// mount a share or call another app's URL handler.
    static func opensExternally(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return ["http", "https", "mailto"].contains(scheme)
    }

    private var isLatest: Bool { latest ?? (chat.path.last?.id == message.id) }

    /// The row under a reply: always under the latest reply, on hover under earlier ones (desktop).
    private var showsActions: Bool {
        #if os(macOS)
        isLatest || hovering || lingering || actionsHovering
        #else
        true
        #endif
    }

    // MARK: Question

    private var showsUserActions: Bool {
        #if os(macOS)
        message.done && (hovering || actionsHovering || lingering)
        #else
        true
        #endif
    }

    private var userBubble: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if let summary = message.contextSummary {
                ContextCompactionLabel(summary: summary).frame(maxWidth: .infinity, alignment: .leading)
            }
            ForEach(Array(message.files.enumerated()), id: \.offset) { _, file in
                Label(file["name"]?.string ?? "File",
                      systemImage: file["type"]?.string == "collection" ? "book" : "doc")
                    .font(look.labelFont)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Palette.canvasStyle, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Palette.separator))
            }
            if isEditing { editor } else {
            SelectableText(text: userText, hugsWidth: true)
                .padding(.horizontal, look.userBubbles ? 16 : 0).padding(.vertical, look.userBubbles ? 11 : 0)
                .background {
                    if look.userBubbles {
                        // Hovering lightens the bubble a little.
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(look.tint)
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(.white.opacity(bubbleHovering ? 0.12 : 0))
                            }
                    }
                }
                .onHover { bubbleHovering = $0 }
                .animation(.easeOut(duration: 0.12), value: bubbleHovering)
                .hangingBelow(alignment: .trailing) { userActions }
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 60)
        .contextMenu {
            Button("Copy", systemImage: "square.on.square") { copy(SkillMentions.readable(message.content, skills: app.skills)) }
            Button("Edit", systemImage: "square.and.pencil") { startEdit() }
        }
    }

    /// The row under a question: copy, edit and more, right-aligned under the bubble,
    /// with the same buttons as the row under a reply but no details.
    private var userActions: some View {
        HStack(spacing: 0) {
            branchSwitcher.padding(.trailing, 4)
            Button { copy(SkillMentions.readable(message.content, skills: app.skills)) } label: { Image(systemName: "square.on.square") }
                .tip("Copy").accessibilityLabel("Copy").uiTestID("message.copy")
            Button { startEdit() } label: { Image(systemName: "square.and.pencil") }
                .tip("Edit").accessibilityLabel("Edit").uiTestID("message.edit")
                .disabled(chat.isStreaming)
            PanelMenu {
                Button("Fork from Here", systemImage: "arrow.triangle.branch") {
                    if let id = chat.chatId { Task { await app.fork(id, at: message.id) } }
                }
                .disabled(chat.isStreaming || chat.chatId == nil)
                .uiTestID("menu.fork")
                Button("Delete Message", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    .disabled(chat.isStreaming || chat.chatId == nil)
                    .uiTestID("menu.deleteMessage")
            } label: { Image(systemName: "ellipsis") }
            .menuStyle(.button).menuIndicator(.hidden)
            .tip("More").accessibilityLabel("More").uiTestID("message.more")
        }
        .buttonStyle(IconButtonStyle())
        .font(look.messageActionFont)
        .imageScale(.small)
        // The last glyph lines up with the bubble's edge.
        .padding(.trailing, look.userBubbles ? 0 : -8)
        // The row hangs below the message's frame, so it keeps itself shown while the pointer is on it.
        .onHover { actionsHovering = $0 }
        .opacity(showsUserActions ? 1 : 0)
        .allowsHitTesting(showsUserActions)
        .animation(.easeOut(duration: 0.12), value: showsUserActions)
    }

    /// The question as selectable text, in the plain (not reply) font.
    private var userText: NSAttributedString {
        let builder = RichTextBuilder(look: look, citationScheme: MarkdownText.citationScheme)
        let text = builder.inline(message.content, plain: true)
        let font = builder.font(look.bodySize, weight: Look.textWeight, design: .default)
        // Skill mentions (`<$id|Name>`) read as `$Name` in the accent colour, never as the raw token.
        let content = text.string
        for mention in SkillMentions.matches(in: content, skills: app.skills).reversed() {
            let range = NSRange(mention.range, in: content)
            text.replaceCharacters(in: range, with: NSAttributedString(string: "$" + mention.label, attributes: [
                .font: builder.font(look.bodySize, weight: Look.strongWeight, design: .default),
                .foregroundColor: PlatformColorType(look.accent),
            ]))
        }
        let style = builder.paragraphStyle(lineHeight: look.lineHeight, spacingBefore: 0)
        let range = NSRange(location: 0, length: text.length)
        text.addAttribute(.paragraphStyle, value: style, range: range)
        text.addAttribute(.baselineOffset, value: max(0, (look.lineHeight - font.ascender + font.descender) / 4), range: range)
        return text
    }

    // MARK: Reply

    /// Tool calls the server saved as waiting for the person's approval.
    private var pendingCalls: [(callId: String, name: String, arguments: String?)] {
        message.output.compactMap { item in
            guard item["type"]?.string == "function_call", item["status"]?.string == "pending",
                  item["approved"]?.bool != true,
                  let id = item["call_id"]?.string ?? item["id"]?.string else { return nil }
            if item["name"]?.string == "ask_user" { return nil }
            return (id, item["name"]?.string ?? "tool", item["arguments"].flatMap(PendingQuestion.pretty))
        }
    }

    /// An `ask_user` call the server saved as waiting for the person's answers, as Open WebUI's
    /// getPendingAskUserFromMessage finds it.
    private var pendingAskUser: (callId: String, prompt: AskUserPrompt)? {
        for item in message.output where item["type"]?.string == "function_call" && item["name"]?.string == "ask_user"
            && item["status"]?.string == "pending" {
            guard let id = item["call_id"]?.string ?? item["id"]?.string else { continue }
            return (id, AskUserPrompt(AskUserPrompt.arguments(of: item), timeout: false))
        }
        return nil
    }

    /// The reply is paused on the person: a question (ask_user, a tool's input or confirmation) or a tool call
    /// waiting for approval. Its chain reads "Waiting for your answer" without a spinner, as the web waits.
    private var waitingForAnswer: Bool {
        if pendingAskUser != nil || !pendingCalls.isEmpty { return true }
        guard let question = chat.pendingQuestion else { return false }
        return question.messageId == message.id || (question.messageId == nil && chat.streamingMessageId == message.id)
    }

    /// While the reply has no answer text yet: what it's doing now, shown inline in the reasoning chain.
    private var liveStatus: String? {
        guard !message.done, message.text.isEmpty, pendingCalls.isEmpty, !waitingForAnswer else { return nil }
        return message.liveStatusLine ?? ""
    }

    private var reply: some View {
        // Worked out once per body: each is a walk over the reply.
        let citations = self.citations
        return replyBody(citations: citations)
            .environment(\.replyLive, !message.done)
            .environment(\.citationLabels, Dictionary(citations.map { ($0.number, $0.label) }) { first, _ in first })
            .environment(\.selectionActions, selectionActions)
    }

    /// Highlight marks a passage of this reply on this device; Reply quotes it in the composer.
    private var selectionActions: SelectionActions {
        let store = HighlightStore.shared
        let id = message.id
        return SelectionActions(
            messageId: id,
            target: ObjectIdentifier(composer),
            highlights: store.highlights(for: id),
            reply: { [composer] text in composer.quote = text },
            highlight: { store.add($0, to: id) },
            removeHighlights: { store.remove($0, from: id) })
    }

    private func replyBody(citations: [Citation]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let summary = message.contextSummary { ContextCompactionLabel(summary: summary) }
            // The reply's items, with thinking written inline in the text lifted out.
            let items = message.displayOutput
            let segments = OutputSegment.split(items, fold: look.collapseSteps)
            let lastStepsId = segments.last(where: \.isSteps)?.id
            let replyFiles = message.replyFiles
            if isEditingReply {
                replyEditor
            } else if message.output.isEmpty && !ReplyContent.hasInlineSteps(message.content) && !DocumentTags.has(message.content) {
                if !message.content.isEmpty {
                    SmoothMarkdown(message.content)
                }
            } else {
                ForEach(segments) { segment in
                    switch segment.kind {
                    case .steps(let items):
                        // The live status rides on the latest chain while the reply has no text.
                        ReasoningChainView(items: items, live: segment.id == lastStepsId ? liveStatus : nil,
                                           waiting: segment.id == lastStepsId && waitingForAnswer)
                            // Leave a wider gap between the thoughts line and the answer under it.
                            .padding(.bottom, segment.id == segments.last?.id ? 0 : 6)
                    case .item(_, let item) where DocumentTool.isCall(item):
                        DocumentCallCard(item: item, chat: chat, result: ArtifactStore.output(of: item, in: items))
                    case .item(_, let item) where SubAgent.isCall(item):
                        SubAgentCallView(item: item, result: SubAgent.output(for: item, in: items), replyModel: message.model)
                    case .item(_, let item):
                        OutputItemView(item: item)
                    }
                }
            }
            // Rich UI from tools (HTMLResponse results), then from actions and `embeds` events, as Open WebUI places them.
            // The Linda Artifacts tool's pages are for plain Open WebUI: here the card and the panel show the document.
            ForEach(Array(message.toolEmbeds.filter { !DocumentTool.isToolName($0.name) }.enumerated()), id: \.offset) { _, embed in
                EmbedView(embed: embed.embed, args: embed.arguments, onMessage: embedMessage)
            }
            ForEach(Array(message.embeds.enumerated()), id: \.offset) { _, embed in
                EmbedView(embed: embed, onMessage: embedMessage)
            }
            if !replyFiles.isEmpty {
                ReplyFilesView(files: replyFiles)
            }
            if let ask = pendingAskUser {
                AskUserCard(prompt: ask.prompt, submit: { answers in
                    Task { await chat.answerSavedAskUser(messageId: message.id, callId: ask.callId, answers: ask.prompt.answersObject(answers)) }
                }, cancel: {
                    Task { await chat.answerSavedAskUser(messageId: message.id, callId: ask.callId, answers: nil) }
                })
                .id(ask.callId)
            }
            ForEach(pendingCalls, id: \.callId) { call in
                ApprovalCard(title: "Allow \(PendingQuestion.toolTitle(call.name))?", message: "",
                             arguments: call.arguments,
                             allowForChat: { chat.allowForChat(call.name) }) { approve in
                    Task { await chat.resolveToolCall(messageId: message.id, callId: call.callId, approve: approve) }
                }
            }
            #if DEBUG
            if ProcessInfo.processInfo.environment["LINDA_SUBAGENT"] != nil, message.id == chat.currentId {
                SubAgentCallView(item: .object(["type": .string("function_call"), "name": .string("delegate_task"), "status": .string("completed"),
                                                "arguments": .string(#"{"title":"Compare vLLM latency settings","task":"Benchmark xhigh vs high reasoning latency on the 35B model and summarize the tradeoffs."}"#)]),
                                 result: "Subagent chat: local:abc\n\nxhigh adds about 40% latency for a small quality gain on hard prompts.",
                                 replyModel: message.model)
                SubAgentReportView(content: "[ASYNC SUBAGENT COMPLETE - 2026-12-11]\nTitle: Scan release notes\nOriginal task: Scan\nSubagent chat: x\nStatus: completed\nDuration: 41s\n--- RESULT ---\nNothing urgent.")
            }
            if ProcessInfo.processInfo.environment["LINDA_LIVE_CHAIN"] != nil, message.id == chat.currentId {
                ReasoningChainView(items: [], live: "")
                ReasoningChainView(items: [.object(["type": .string("reasoning"), "status": .string("completed"),
                                                    "content": .array([.object(["text": .string("Let me look up the pages.")])])]),
                                           .object(["type": .string("function_call"), "name": .string("search_web"), "status": .string("completed"),
                                                    "arguments": .string(#"{"query":"crusoe cloud"}"#)])],
                                   live: "Reading 10 page(s)…")
            }
            // Screenshot hook: a tool's Rich UI embed, an action button and follow-ups on the latest reply.
            if ProcessInfo.processInfo.environment["LINDA_PLUGINS"] != nil, message.id == chat.currentId {
                EmbedView(embed: "<html><body style='font:14px -apple-system;margin:0;padding:16px;background:#f4efe6'><b>Rich UI embed</b><p id=a></p><button onclick=\"parent.postMessage({type:'input:prompt',text:'Hello from the embed'},'*')\">Fill composer</button><script>document.getElementById('a').textContent='args: '+window.args</script></body></html>",
                          args: #"{"city":"Berlin"}"#, onMessage: embedMessage)
                HStack(spacing: 0) {
                    ActionButton(action: ModelAction(id: "demo", name: "Summarize", description: "Sample action", icon: nil), running: false) {}
                    ActionButton(action: ModelAction(id: "demo2", name: "Running", description: "", icon: nil), running: true) {}
                }.buttonStyle(IconButtonStyle())
                FollowUpsView(followUps: ["What else should I know?", "Give me an example"]) { _ in }
                    .task { app.notify(PluginNotice(kind: "success", text: "Sample plugin notification")) }
            }
            if ProcessInfo.processInfo.environment["LINDA_APPROVAL"] != nil, message.id == chat.currentId {
                ApprovalCard(title: "Allow Web Search?", message: "",
                             arguments: "{\n  \"query\": \"qwen4 xhigh latency\"\n}", allowForChat: {}) { _ in }
            }
            #endif
            if let request = chat.secretRequest, request.messageId == message.id {
                ApprovalCard(title: "Use \(request.references.count == 1 ? "a secret" : "\(request.references.count) secrets") from 1Password?",
                             message: "The values are sent to the model for this chat only. They aren't saved in the chat.",
                             arguments: request.references.map { $0.replacingOccurrences(of: "op://", with: "") }.joined(separator: "\n"),
                             allowForChat: { Task { await chat.answerSecretRequest(allow: true, forChat: true) } }) { allow in
                    Task { await chat.answerSecretRequest(allow: allow) }
                }
            }
            if let question = chat.pendingQuestion, question.messageId == message.id || (question.messageId == nil && chat.streamingMessageId == message.id) {
                QuestionCard(question: question, answer: { chat.answer($0) }, allowForChat: { chat.allowForChat($0) })
            }
            // Before any step arrives, the live status is a chain line of its own.
            if let liveStatus, !segments.contains(where: \.isSteps) {
                ReasoningChainView(items: [], live: liveStatus)
            }
            if let error = message.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(look.labelFont).foregroundStyle(.red)
            }
            // Sources the reply doesn't cite inline still get a row of chips.
            if !citations.isEmpty, !Self.citesInline(message.text) {
                FlowLayout(spacing: 6) {
                    ForEach(citations) { citation in
                        Button {
                            app.openSource = SourceSelection(citation: citation, passages: citation.passages)
                        } label: {
                            HStack(spacing: 5) {
                                Text("\(citation.number)").foregroundStyle(Palette.secondaryText)
                                Image(systemName: citation.url != nil ? "globe" : "doc.text")
                                    .foregroundStyle(Palette.secondaryText)
                                Text(citation.title).lineLimit(1).foregroundStyle(Palette.text)
                            }
                            .font(look.captionFont)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .frame(maxWidth: 260)
                        }
                        .buttonStyle(PillButtonStyle(compact: true))
                        .tip(citation.title)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 2)
            }
            if message.done { actions.padding(.top, 2) }
            // A new version paused on a question still lets the person look back at the versions before it.
            else if waitingForAnswer { branchSwitcher.buttonStyle(IconButtonStyle()).font(look.messageActionFont).imageScale(.small).padding(.top, 2) }
            if message.done, ratingForm, let rating = message.rating {
                RatingForm(message: message, rating: rating, chat: chat) { ratingForm = false }
                    .id(rating)
                    .padding(.top, 6)
                    .transition(.opacity)
            }
            if message.done, isLatest || app.userSettings.keepFollowUpPrompts, !message.followUps.isEmpty, !chat.isStreaming {
                FollowUpsView(followUps: message.followUps) { followUp($0) }
                    .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == MarkdownText.citationScheme else { return Self.opensExternally(url) ? .systemAction : .discarded }
            let ids = String(url.absoluteString.dropFirst(MarkdownText.citationScheme.count + 1)).removingPercentEncoding ?? ""
            if let selection = SourceSelection.resolve(ids, in: citations) { app.openSource = selection }
            return .handled
        })
        #if os(macOS)
        // On iPhone a long press selects text; the same actions sit in the row under the reply.
        .contextMenu {
            Button("Copy", systemImage: "square.on.square") { copy(message.text) }
            Button("Read Aloud", systemImage: "speaker.wave.2") { readAloud() }
            Button("Open in Reader", systemImage: "doc.plaintext") { reading = true }
            Button("Regenerate", systemImage: "arrow.clockwise") { regenerate() }
            Button("Edit", systemImage: "square.and.pencil") { startReplyEdit() }.disabled(chat.isStreaming || chat.chatId == nil)
        }
        #endif
    }

    /// The row under a reply: copy, read aloud, Reader, retry and more, then the reply's details
    /// (when, which model, tokens, the server's status) inline in gray.
    private var actions: some View {
        Group {
            if inReplyColumn {
                // A narrow column: the details get a line of their own under the buttons.
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 0) { actionButtons }
                    replyDetails.padding(.leading, 8)
                }
            } else {
                HStack(spacing: 0) {
                    actionButtons
                    replyDetails.padding(.leading, 8)
                }
            }
        }
        .buttonStyle(IconButtonStyle())
        .font(look.messageActionFont)
        .imageScale(.small)
        // The first glyph lines up with the reply's text (it sits centred in its 28-point button).
        .padding(.leading, -11)
        // Kept shown while the pointer is on the row itself, as the question's row is.
        .onHover { actionsHovering = $0 }
        .opacity(showsActions ? 1 : 0)
        .allowsHitTesting(showsActions)
        .animation(.easeOut(duration: 0.12), value: showsActions)
    }

    @ViewBuilder private var actionButtons: some View {
            Button { copy(message.text) } label: { Image(systemName: "square.on.square") }
                .tip("Copy").accessibilityLabel("Copy").uiTestID("reply.copy")
            Button { readAloud() } label: {
                Image(systemName: speech.speakingId == message.id ? "stop.circle" : "speaker.wave.2")
            }
            .tip(speech.speakingId == message.id ? "Stop reading" : "Read aloud")
            .accessibilityLabel(speech.speakingId == message.id ? "Stop reading" : "Read aloud")
            .uiTestID("reply.readAloud")
            Button { reading = true } label: { Image(systemName: "doc.plaintext") }
                .tip("Reader").accessibilityLabel("Open in Reader").uiTestID("reply.reader")
            rateButton(1)
            rateButton(-1)
            #if os(macOS)
            // On a phone it's in More, so the row fits the width.
            Button { startReplyEdit() } label: { Image(systemName: "square.and.pencil") }
                .tip("Edit").accessibilityLabel("Edit").uiTestID("reply.edit")
                .disabled(chat.isStreaming || chat.chatId == nil)
            #endif
            RegenerateMenu { guidance in regenerate(guidance: guidance) }
                .disabled(chat.isStreaming)
                .uiTestID("reply.retry")
            if chat.offersContinue(message, isLatest: isLatest) {
                Button { Task { await chat.continueReply(message, codeInterpreter: chat.codeInterpreter) } } label: {
                    Image(systemName: "arrow.right.to.line")
                }
                .tip("Continue Response").accessibilityLabel("Continue Response").uiTestID("reply.continue")
            }
            // The model's Action functions, as buttons beside Retry.
            ForEach(modelActions) { action in
                ActionButton(action: action, running: chat.runningActions.contains(action.id + "|" + message.id)) {
                    Task { await chat.runAction(action, on: message) }
                }
                .disabled(chat.isStreaming || chat.chatId == nil)
            }
            PanelMenu {
                #if os(iOS)
                Button("Edit", systemImage: "square.and.pencil") { startReplyEdit() }
                    .disabled(chat.isStreaming || chat.chatId == nil)
                #endif
                Button("Fork from Here", systemImage: "arrow.triangle.branch") {
                    if let id = chat.chatId { Task { await app.fork(id, at: message.id) } }
                }
                .disabled(chat.isStreaming || chat.chatId == nil)
                .uiTestID("menu.fork")
                Button("Delete Message", systemImage: "trash", role: .destructive) { confirmingDelete = true }
                    .disabled(chat.isStreaming || chat.chatId == nil)
                    .uiTestID("menu.deleteMessage")
            } label: { Image(systemName: "ellipsis") }
            .menuStyle(.button).menuIndicator(.hidden)
            .tip("More").accessibilityLabel("More").uiTestID("reply.more")
            branchSwitcher.padding(.leading, 4)
    }

    /// Tokens the model wrote for this reply, and what it read, when the server reported them.
    private var tokenCounts: (input: Int?, output: Int)? {
        guard let usage = message.usage, !usage.isNull,
              let output = usage["completion_tokens"]?.int ?? usage["output_tokens"]?.int ?? usage["eval_count"]?.int,
              output > 0 else { return nil }
        return (usage["prompt_tokens"]?.int ?? usage["input_tokens"]?.int ?? usage["prompt_eval_count"]?.int, output)
    }

    /// "42 minutes ago · Qwen 3 · 512 tokens · status", one gray line.
    private var replyDetails: some View {
        HStack(spacing: 0) {
            let parts = detailParts
            if let date = sentDate {
                TimelineView(.everyMinute) { context in
                    Text(Self.relative(date, now: context.date))
                }
                .help(date.formatted(date: .abbreviated, time: .shortened))
            }
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if sentDate != nil || index > 0 { Text(" · ") }
                Text(part.text).lineLimit(1).truncationMode(.tail).help(part.help)
            }
        }
        .font(look.labelFont)
        .foregroundStyle(Palette.secondaryText)
        .lineLimit(1)
    }

    private var detailParts: [(text: String, help: String)] {
        var parts: [(String, String)] = []
        // A column's header names the model already.
        if inReplyColumn {
        } else if let picked = message.selectedModelId, let model = message.model, picked != model {
            // An Arena model: the one it picked answered.
            parts.append((app.modelName(picked), "\(app.modelName(model)) picked \(picked)"))
        } else if let model = message.model {
            parts.append((app.modelName(model), model))
        }
        if let tokens = tokenCounts {
            let output = tokens.output.formatted()
            parts.append(("\(output) tokens", tokens.input.map { "\($0.formatted()) in, \(output) out" } ?? "\(output) tokens out"))
        }
        if let status = message.statusLine { parts.append((status, status)) }
        return parts
    }

    /// "Just now", "42 minutes ago", "Yesterday"…
    static func relative(_ date: Date, now: Date) -> String {
        if now.timeIntervalSince(date) < 60 { return "Just now" }
        return Date.RelativeFormatStyle(presentation: .named, unitsStyle: .wide, capitalizationContext: .beginningOfSentence).format(date)
    }

    @ViewBuilder private var branchSwitcher: some View {
        let position = branch ?? chat.branchPosition(of: message)
        if position.count > 1 {
            HStack(spacing: 2) {
                Button { chat.switchBranch(of: message, by: -1) } label: { Image(systemName: "chevron.left") }
                    .accessibilityLabel("Previous version").tip("Previous version").uiTestID("version.previous")
                    .disabled(position.index <= 1)
                Text("\(position.index) / \(position.count)").font(look.captionFont).monospacedDigit().uiTestID("version.position")
                Button { chat.switchBranch(of: message, by: 1) } label: { Image(systemName: "chevron.right") }
                    .accessibilityLabel("Next version").tip("Next version").uiTestID("version.next")
                    .disabled(position.index >= position.count)
            }
            .disabled(chat.isStreaming)
        }
    }

    // MARK: Actions

    /// Edits the question in place on every device, as Open WebUI does, so the composer keeps what is
    /// being typed there and its attachments.
    private func startEdit() {
        let parts = SkillMentions.extract(message.content, skills: app.skills)
        editText = parts.text
        editMentions = parts.mentions
        isEditing = true
    }

    private func saveInPlace() {
        let text = SkillMentions.outgoing(editText, mentions: editMentions)
        isEditing = false
        Task { await chat.saveQuestion(message, newText: text) }
    }

    private func saveEdit() {
        let text = SkillMentions.outgoing(editText, mentions: editMentions)
        isEditing = false
        Task { await chat.edit(message, newText: text, model: composer.model, also: composer.also,
                               codeInterpreter: chat.codeInterpreter) }
    }

    /// The question turned into an editable field in place, as in Open WebUI.
    private var editor: some View {
        VStack(alignment: .trailing, spacing: 10) {
            if !editMentions.isEmpty {
                SkillMentionChips(mentions: $editMentions)
            }
            TextField("Message", text: $editText, axis: .vertical)
                .uiTestID("edit.field")
                .textFieldStyle(.plain)
                .font(look.plainFont)
                .lineLimit(1...20)
                // As the Send button, not while a reply streams: the edit would be closed and not sent.
                .onSubmit { if !chat.isStreaming { saveEdit() } }
                .onKeyPress(.escape) { isEditing = false; return .handled }
            HStack(spacing: 8) {
                Button("Cancel") { isEditing = false }
                    .buttonStyle(.bordered)
                    .uiTestID("edit.cancel")
                // Changes the question in place, with no new reply, as Open WebUI's Save does.
                Button("Save") { saveInPlace() }
                    .buttonStyle(.bordered)
                    .uiTestID("edit.save")
                    .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && editMentions.isEmpty)
                Button("Send") { saveEdit() }
                    .prominentButton()
                    .uiTestID("edit.send")
                    .disabled((editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && editMentions.isEmpty)
                              || chat.isStreaming)
            }
            .controlSize(.regular)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(look.tint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var modelActions: [ModelAction] {
        app.models.first { $0.id == message.model }?.actions ?? []
    }

    /// What an embed asks of the chat: fill the composer, or send (after the person says yes).
    private func embedMessage(_ request: EmbedView.EmbedMessage) {
        switch request {
        case .prompt(let text):
            // Only fill an empty composer, so an embed can't replace what the person is typing.
            if composer.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { composer.text = text }
        case .submitPrompt(let text): embedPrompt = text
        case .submit:
            let text = composer.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { embedPrompt = text }
        }
    }

    /// A follow-up's click, as the web's: into the message field (Insert Follow-Up Prompt), or sent after this
    /// reply, a branch from it when it isn't the latest.
    private func followUp(_ text: String) {
        if app.userSettings.insertFollowUpPrompt {
            composer.text = text
            return
        }
        if isLatest { return sendPrompt(text) }
        Task { await chat.send(text, attachments: [], model: composer.model, also: composer.also,
                               codeInterpreter: chat.codeInterpreter, after: message.id) }
    }

    private func sendPrompt(_ text: String) {
        if composer.text.trimmingCharacters(in: .whitespacesAndNewlines) == text.trimmingCharacters(in: .whitespacesAndNewlines) {
            composer.text = ""
        }
        Task { await chat.send(text, attachments: [], model: composer.model, also: composer.also,
                               codeInterpreter: chat.codeInterpreter) }
    }

    private func regenerate(guidance: String? = nil) {
        Task { await chat.regenerate(message, model: composer.model, also: composer.also, codeInterpreter: chat.codeInterpreter,
                                     guidance: guidance) }
    }

    /// Thumbs up (1) or down (-1), filled when that's the reply's rating, as under Open WebUI's replies.
    private func rateButton(_ rating: Int) -> some View {
        let up = rating > 0
        let on = message.rating == rating
        return Button {
            withAnimation(.easeOut(duration: 0.15)) { ratingForm = true }
            Task { await chat.rate(message, rating) }
        } label: {
            Image(systemName: (up ? "hand.thumbsup" : "hand.thumbsdown") + (on ? ".fill" : ""))
        }
        .tip(up ? "Good Response" : "Bad Response")
        .accessibilityLabel(up ? "Good Response" : "Bad Response")
        .accessibilityAddTraits(on ? .isSelected : [])
        .disabled(chat.isStreaming || chat.chatId == nil)
        .uiTestID(up ? "reply.thumbsUp" : "reply.thumbsDown")
    }

    private func startReplyEdit() {
        replyEditText = message.text
        isEditingReply = true
    }

    /// The reply as an editable field in place: Save rewrites it, Save As Copy keeps it and adds the
    /// edited text as a new version beside it, as in Open WebUI.
    private var replyEditor: some View {
        VStack(alignment: .trailing, spacing: 10) {
            TextField("Reply", text: $replyEditText, axis: .vertical)
                .uiTestID("replyEdit.field")
                .textFieldStyle(.plain)
                .font(look.plainFont)
                .lineLimit(1...30)
                .onKeyPress(.escape) { isEditingReply = false; return .handled }
            HStack(spacing: 8) {
                Button("Save As Copy") {
                    isEditingReply = false
                    let text = replyEditText
                    Task { await chat.saveReplyCopy(message, newText: text) }
                }
                .buttonStyle(.bordered)
                .uiTestID("replyEdit.saveAsCopy")
                Spacer()
                Button("Cancel") { isEditingReply = false }
                    .buttonStyle(.bordered)
                    .uiTestID("replyEdit.cancel")
                Button("Save") {
                    isEditingReply = false
                    let text = replyEditText
                    Task { await chat.saveReply(message, newText: text) }
                }
                .prominentButton()
                .uiTestID("replyEdit.save")
            }
            .controlSize(.regular)
            .disabled(replyEditText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || chat.isStreaming)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .background(look.tint, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func readAloud() {
        if speech.speakingId == message.id { speech.stop(); return }
        guard let api = app.api else { return }
        Task {
            do { try await speech.speak(message.text, id: message.id, api: api, voice: app.voice, rate: app.userSettings.playbackRate) }
            catch { app.lastError = error.localizedDescription }
        }
    }

    private func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }
}

/// Renders an answer item; thinking, tools and code go in the reasoning chain.
struct OutputItemView: View {
    let item: JSONValue

    var body: some View {
        if item["type"]?.string == "message" {
            let text = (item["content"]?.array ?? []).compactMap { $0["text"]?.string }.joined()
            if !text.isEmpty { SmoothMarkdown(text) }
        }
    }
}

private struct HangingBelow<Accessory: View>: ViewModifier {
    let alignment: HorizontalAlignment
    let accessory: Accessory

    func body(content: Content) -> some View {
        #if os(macOS)
        // Desktop: the action row sits in the gap under the message, so it never adds to message spacing.
        content.overlay(alignment: Alignment(horizontal: alignment, vertical: .bottom)) {
            accessory
                .padding(.top, 4)
                .alignmentGuide(.bottom) { $0[.top] }
        }
        #else
        VStack(alignment: alignment, spacing: 6) {
            content
            accessory
        }
        #endif
    }
}

extension View {
    func hangingBelow<A: View>(alignment: HorizontalAlignment, @ViewBuilder _ accessory: () -> A) -> some View {
        modifier(HangingBelow(alignment: alignment, accessory: accessory()))
    }
}

/// Reply output split into answer items and groups of intermediate steps (thinking, tools, code), in
/// the order they came, as Open WebUI shows them: each run of steps is one group where it happened, so
/// thinking after some of the text shows after that text. With `fold` (Open WebUI's "collapse
/// intermediate steps"), a reply that used tools shows all its work before the final answer, the text
/// between steps included, as one group at the top, and only the text after the last step stays open.
struct OutputSegment: Identifiable {
    enum Kind { case steps([JSONValue]), item(Int, JSONValue) }
    let id: Int
    let kind: Kind

    var isSteps: Bool {
        if case .steps = kind { return true }
        return false
    }

    static let stepTypes: Set<String> = ["reasoning", "function_call", "function_call_output", "tool", "open_webui:code_interpreter"]

    /// `next` as the card for a run of edits ending in it, when `previous` (the run so far) edits the same
    /// document (passages, sections or slides, such as the sections of a document being filled in); it carries the
    /// run's length in `_edits`.
    static func mergedDocumentEdit(_ previous: JSONValue, _ next: JSONValue) -> JSONValue? {
        guard DocumentTool.isCall(previous), DocumentTool.isCall(next),
              let first = DocumentTool.operation(of: previous["name"]?.string ?? ""), !first.makesWhole,
              let second = DocumentTool.operation(of: next["name"]?.string ?? ""), !second.makesWhole,
              let id = DocumentTool.fields(of: next)["id"], id.complete,
              DocumentTool.fields(of: previous)["id"]?.value == id.value,
              var object = next.object else { return nil }
        object["_edits"] = .number(Double((previous["_edits"]?.int ?? 1) + 1))
        return .object(object)
    }

    static func split(_ output: [JSONValue], fold: Bool = false) -> [OutputSegment] {
        var segments: [OutputSegment] = []
        var groups: [Int: [JSONValue]] = [:]
        var openGroup: Int?
        var groupOfCall: [String: Int] = [:]
        // Sub-agent and document calls get rows of their own; their outputs are shown in them.
        let subAgentCalls = Set(output.filter { SubAgent.isCall($0) || DocumentTool.isCall($0) }.compactMap { $0["call_id"]?.string })
        for (index, item) in output.enumerated() {
            let type = item["type"]?.string ?? ""
            if type == "function_call_output", let id = item["call_id"]?.string {
                // Their outputs are shown inside the sub-agent row.
                if subAgentCalls.contains(id) { continue }
                // An output belongs with its call, wherever the call's group is.
                if let group = groupOfCall[id] { groups[group]?.append(item); continue }
            }
            // Sub-agent calls get their own row, so they stay visible when steps are collapsed.
            if stepTypes.contains(type) && !SubAgent.isCall(item) && !DocumentTool.isCall(item) {
                if openGroup == nil {
                    openGroup = segments.count
                    segments.append(OutputSegment(id: index, kind: .steps([])))
                }
                groups[openGroup!, default: []].append(item)
                if type != "function_call_output", let id = item["call_id"]?.string ?? item["id"]?.string {
                    groupOfCall[id] = openGroup
                }
            } else if type == "message" && isBlank(item) {
                // An empty message item (one just started) doesn't break a run of steps.
                continue
            } else if let last = segments.last, case .item(_, let previous) = last.kind,
                      let merged = Self.mergedDocumentEdit(previous, item) {
                // Edits to one document in a row show as one card, of the last version (the Claude app's way).
                segments[segments.count - 1] = OutputSegment(id: last.id, kind: .item(index, merged))
            } else {
                openGroup = nil
                segments.append(OutputSegment(id: index, kind: .item(index, item)))
            }
        }
        for (at, items) in groups {
            segments[at] = OutputSegment(id: segments[at].id, kind: .steps(items))
        }
        return fold ? folded(segments) : segments
    }

    /// Open WebUI's `foldOutputSteps`: everything before the trailing answer text in one group, when the
    /// reply used a tool and nothing there waits on the person or has a row of its own.
    private static func folded(_ segments: [OutputSegment]) -> [OutputSegment] {
        var answerStart = segments.count
        while answerStart > 0, case .item(_, let item) = segments[answerStart - 1].kind, item["type"]?.string == "message" {
            answerStart -= 1
        }
        var work: [JSONValue] = []
        for segment in segments[..<answerStart] {
            switch segment.kind {
            case .steps(let items): work += items
            case .item(_, let item):
                guard item["type"]?.string == "message" else { return segments }
                work.append(item)
            }
        }
        let usedTool = work.contains { ["function_call", "tool", "open_webui:code_interpreter"].contains($0["type"]?.string ?? "") }
        let waiting = work.contains { ReplyContent.approvalStatuses.contains($0["status"]?.string ?? "") }
        guard usedTool, !waiting, let first = segments.first else { return segments }
        return [OutputSegment(id: first.id, kind: .steps(work))] + segments[answerStart...]
    }

    private static func isBlank(_ item: JSONValue) -> Bool {
        (item["content"]?.array ?? []).allSatisfy { ($0["text"]?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }
}

/// Approval card: what the tool wants to do, with Deny and Allow.
struct ApprovalCard: View {
    @Environment(Look.self) private var look
    let title: String
    let message: String
    let arguments: String?
    var allowForChat: (() -> Void)? = nil
    let decide: (Bool) -> Void
    @State private var showArguments = true
    @State private var sent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised").foregroundStyle(.tint)
                Text(title).font(look.uiFont.weight(.semibold))
            }
            if !message.isEmpty {
                Text(message).font(look.labelFont).foregroundStyle(Palette.secondaryText).textSelection(.enabled)
            }
            if let arguments {
                ScrollView {
                    Text(arguments).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(maxHeight: 160)
                .fixedSize(horizontal: false, vertical: true)
                .background(look.tint, in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Spacer()
                // No keyboard shortcuts: the card stays in the transcript, so Escape or Return
                // pressed for something else would answer it, and several cards would share them.
                Button("Deny") { sent = true; decide(false) }
                if let allowForChat {
                    Button("Allow for this chat") { sent = true; allowForChat() }
                }
                Button(allowForChat == nil ? "Allow" : "Allow once") { sent = true; decide(true) }
                    .prominentButton()
            }
            .controlSize(.regular)
            .disabled(sent)
        }
        .padding(14)
        .frame(maxWidth: 560, alignment: .leading)
        .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.hairline))
        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
    }
}

/// A question a running tool asks: approve it, or type an answer.
struct QuestionCard: View {
    @Environment(Look.self) private var look
    let question: PendingQuestion
    let answer: (JSONValue) -> Void
    var allowForChat: (String) -> Void = { _ in }
    @State private var text = ""

    var body: some View {
        switch question.kind {
        case .confirm:
            ApprovalCard(title: question.title, message: question.message, arguments: question.arguments,
                         allowForChat: question.toolName.map { name in { allowForChat(name) } }) { answer(.bool($0)) }
        case .askUser(let prompt):
            AskUserCard(prompt: prompt, submit: { answers in
                answer(prompt.answeredReply(answers) ?? AskUserPrompt.cancelledReply)
            }, cancel: { answer(AskUserPrompt.cancelledReply) })
            .id(question.id)
        case .elicitation(let request):
            ElicitationCard(request: request, reply: answer).id(question.id)
        case .input(let input):
            VStack(alignment: .leading, spacing: 10) {
                Text(question.title).font(look.uiFont.weight(.semibold))
                if !question.message.isEmpty {
                    Text(LocalizedStringKey(question.message)).font(look.labelFont).foregroundStyle(Palette.secondaryText)
                        .textSelection(.enabled)
                }
                Group {
                    if !input.options.isEmpty {
                        Picker(input.placeholder.isEmpty ? "Choose" : input.placeholder, selection: $text) {
                            if !input.options.contains(where: { $0.value == text }) {
                                Text(input.placeholder.isEmpty ? "Select an option" : input.placeholder).tag(text)
                            }
                            ForEach(input.options, id: \.value) { Text($0.label).tag($0.value) }
                        }
                        .labelsHidden()
                    } else if input.secure {
                        SecureField(input.placeholder, text: $text).textFieldStyle(.roundedBorder)
                    } else {
                        TextField(input.placeholder, text: $text).textFieldStyle(.roundedBorder)
                    }
                }
                .onAppear { text = input.value }
                .onSubmit { answer(.string(text)) }
                HStack {
                    Spacer()
                    // No Escape shortcut: the card stays in the transcript, so Escape pressed for something else would answer it.
                    Button("Cancel") { answer(.bool(false)) }
                    Button("Submit") { answer(.string(text)) }.prominentButton()
                }
            }
            .padding(14)
            .frame(maxWidth: 560, alignment: .leading)
            .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.hairline))
        }
    }
}

/// Retry's menu, as Open WebUI's RegenerateMenu: a change to suggest, Try Again, Add Details and More Concise.
struct RegenerateMenu: View {
    @Environment(Look.self) private var look
    let regenerate: (String?) -> Void

    var body: some View {
        PanelMenu(width: 260) {
            GuidanceField(submit: regenerate)
            MenuDivider()
            Button("Try Again", systemImage: "arrow.clockwise") { regenerate(nil) }.uiTestID("retry.tryAgain")
            Button("Add Details", systemImage: "text.badge.plus") { regenerate("Add Details") }.uiTestID("retry.addDetails")
            Button("More Concise", systemImage: "text.badge.minus") { regenerate("More Concise") }.uiTestID("retry.moreConcise")
        } label: { Image(systemName: "arrow.clockwise") }
        .menuStyle(.button).menuIndicator(.hidden)
        .tip("Regenerate").accessibilityLabel("Regenerate")
    }

    /// "Suggest a change": what's typed goes with the new reply as a hint.
    private struct GuidanceField: View {
        @Environment(Look.self) private var look
        @Environment(\.closePanel) private var closePanel
        let submit: (String?) -> Void
        @State private var text = ""

        var body: some View {
            HStack(spacing: 6) {
                TextField("Suggest a change", text: $text)
                    .uiTestID("retry.suggestion")
                    .textFieldStyle(.plain)
                    .font(look.uiFont)
                    .onSubmit(send)
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 16)) }
                    .buttonStyle(.plain)
                    .foregroundStyle(text.trimmingCharacters(in: .whitespaces).isEmpty ? AnyShapeStyle(Palette.secondaryText) : AnyShapeStyle(.tint))
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Submit suggestion")
                    .uiTestID("retry.submitSuggestion")
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
        }

        private func send() {
            let hint = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !hint.isEmpty else { return }
            text = ""
            closePanel()
            submit(hint)
        }
    }
}

/// Open WebUI's "How would you rate this response?" form, inline under a rated reply in the command palette's
/// look: a 1–10 score (6–10 after thumbs up, 1–5 after thumbs down), a reason from the web app's list, and a
/// comment; Save keeps them in the reply's annotation and its feedback for Admin › Evaluations.
struct RatingForm: View {
    @Environment(Look.self) private var look
    let message: ChatMessage
    let rating: Int
    let chat: ChatController
    let close: () -> Void
    @State private var score: Int?
    @State private var reason: String?
    @State private var comment = ""
    @State private var saving = false

    static let likeReasons: [(String, String)] = [
        ("accurate_information", "Accurate information"), ("followed_instructions_perfectly", "Followed instructions perfectly"),
        ("showcased_creativity", "Showcased creativity"), ("positive_attitude", "Positive attitude"),
        ("attention_to_detail", "Attention to detail"), ("thorough_explanation", "Thorough explanation"), ("other", "Other"),
    ]
    static let dislikeReasons: [(String, String)] = [
        ("dont_like_the_style", "Don't like the style"), ("too_verbose", "Too verbose"), ("not_helpful", "Not helpful"),
        ("not_factually_correct", "Not factually correct"), ("didnt_fully_follow_instructions", "Didn't fully follow instructions"),
        ("refused_when_it_shouldnt_have", "Refused when it shouldn't have"), ("being_lazy", "Being lazy"), ("other", "Other"),
    ]

    /// The scores a thumb allows, as the web app's scale does: up 6–10, down 1–5.
    static func allows(_ score: Int, rating: Int) -> Bool { rating < 0 ? score <= 5 : score >= 6 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("How would you rate this response?").font(look.uiFont).foregroundStyle(Palette.text)
                Spacer(minLength: 8)
                CommandPaletteCloseButton(action: close).uiTestID("rating.close")
            }
            HStack(spacing: 4) {
                ForEach(1...10, id: \.self) { n in
                    let on = score == n
                    Button { score = n } label: {
                        Text("\(n)").font(look.captionFont).monospacedDigit()
                            .frame(width: 26, height: 26)
                            .background(on ? Palette.text.opacity(0.12) : .clear, in: Circle())
                            .overlay(Circle().strokeBorder(Palette.text.opacity(on ? 0.2 : 0.1)))
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Self.allows(n, rating: rating) ? Palette.text : Palette.secondaryText.opacity(0.5))
                    .disabled(!Self.allows(n, rating: rating))
                    .accessibilityLabel("Rate \(n) out of 10")
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .uiTestID("rating.score.\(n)")
                }
                Spacer(minLength: 8)
                Text("1 Awful · 10 Amazing").font(look.captionFont).foregroundStyle(Palette.secondaryText)
            }
            Text("Why?").font(look.captionFont).foregroundStyle(Palette.secondaryText)
            FlowLayout(spacing: 5, leading: true) {
                ForEach(rating < 0 ? Self.dislikeReasons : Self.likeReasons, id: \.0) { key, title in
                    let on = reason == key
                    Button { reason = on ? nil : key } label: {
                        Text(title).font(look.captionFont)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(on ? Palette.text.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.text.opacity(on ? 0.18 : 0.1)))
                    }
                    .buttonStyle(HoverButtonStyle())
                    .foregroundStyle(on ? Palette.text : Palette.secondaryText)
                    .accessibilityAddTraits(on ? .isSelected : [])
                    .uiTestID("rating.reason.\(key)")
                }
            }
            TextField("Feel free to add specific details", text: $comment, axis: .vertical)
                .textFieldStyle(.plain)
                .font(look.uiFont)
                .lineLimit(1...5)
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Palette.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .uiTestID("rating.comment")
            HStack {
                Spacer()
                Button {
                    saving = true
                    Task {
                        if await chat.saveRatingDetails(message, reason: reason, comment: comment, score: score) { close() }
                        saving = false
                    }
                } label: {
                    Text("Save").font(look.uiFont).padding(.horizontal, 12).padding(.vertical, 5)
                }
                .prominentButton()
                .controlSize(.small)
                .disabled(saving)
                .uiTestID("rating.save")
            }
        }
        .padding(14)
        .background(Palette.text.opacity(0.03), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Palette.hairline))
        .frame(maxWidth: 560, alignment: .leading)
        .onAppear {
            reason = message.ratingReason.flatMap { $0.isEmpty ? nil : $0 }
            comment = message.ratingComment ?? ""
            score = message.ratingScore.flatMap { Self.allows($0, rating: rating) ? $0 : nil }
        }
        .uiTestContainer("rating.form")
    }
}

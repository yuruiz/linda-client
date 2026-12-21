//
//  ChatBar.swift
//  Linda
//
//  Created by Mustafa on 12/14/26.
//

import SwiftUI
import UniformTypeIdentifiers

@Observable
final class ComposerState {
    var text = ""
    var attachments: [Attachment] = []
    var model = ""
    /// Models picked beside `model` (the model menu's checkboxes): each answers, side by side.
    var also: [String] = []
    /// Set while editing an earlier question (sends as a new branch).
    var editing: ChatMessage?
    /// Text picked from a reply with Reply; it goes out as a quote above the message.
    var quote: String?
    /// Skills picked with `$` or `/`, shown as chips above the text; they go out as `<$id|Name>` ahead of it.
    var mentions: [SkillMention] = []
    /// Whether the text field has the focus, and when a bar holding it went away: the bar that replaces
    /// it (a new chat's large bar giving way to the one under the conversation, or the page reopening as
    /// the saved chat) takes the focus over, so what's typed right after Send lands in the field.
    var isFocused = false
    var focusLeftAt: Date?

    /// Whether a bar appearing now should take the focus.
    var focusHandedOver: Bool {
        isFocused || focusLeftAt.map { Date().timeIntervalSince($0) < 1 } == true
    }

    /// Whether there's anything to send: typed text, or skill mentions on their own.
    var hasContent: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !mentions.isEmpty
    }

    /// What was typed with the mentions' tokens ahead of it.
    var mentionedText: String { SkillMentions.outgoing(text, mentions: mentions) }

    /// The message to send: the quote, if any, as a Markdown block quote above the mentions and what was typed.
    var outgoingText: String {
        guard let quote, !quote.isEmpty else { return mentionedText }
        let quoted = quote.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        return quoted + "\n\n" + mentionedText
    }

    /// Puts a saved message back in the composer: its mention tokens become chips, the rest is the text.
    func load(_ content: String, skills: [SkillItem]) {
        let parts = SkillMentions.extract(content, skills: skills)
        text = parts.text
        mentions = parts.mentions
    }

    /// Hands a message back to the composer after what is being typed, as Open WebUI's draftPrompt does.
    func restore(_ content: String, skills: [SkillItem]) {
        let parts = SkillMentions.extract(content, skills: skills)
        let draft = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = draft.isEmpty ? parts.text : text.replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) + "\n\n" + parts.text
        mentions += parts.mentions.filter { new in !mentions.contains(new) }
    }
}

/// The chat bar: `.inline` under a conversation, `.large` on a new chat's page.
/// Both share the text, attachments, queue, tools and the model pickers.
struct ChatBar: View {
    enum Style {
        case inline, large
    }

    @Environment(Look.self) private var look
    @Environment(AppModel.self) private var app
    let style: Style
    @Bindable var state: ComposerState
    let chat: ChatController
    /// The empty text field's prompt under a conversation.
    var placeholder = "Reply"
    var onVoice: () -> Void

    #if DEBUG
    @State private var showingTools = ProcessInfo.processInfo.environment["LINDA_TOOLS"] != nil
    #else
    @State private var showingTools = false
    #endif
    @State private var importing = false
    @State private var valvesTarget: ValvesTarget?
    @State private var recorder = AudioRecorder()
    @State private var transcribing = false
    @State private var slashMenu = SlashCommandMenu()
    #if os(iOS)
    /// Whether the text field is first responder; `ComposerTextView` keeps it and UIKit in step.
    @State private var focused = false
    #else
    @FocusState private var focused: Bool
    #endif

    var body: some View {
        // One layout for both styles, with the text field always in the same place: a new chat's large bar
        // turning into the one under the conversation keeps the same field, its focus and what's typed,
        // so a second message typed straight after the first Send isn't lost in the swap.
        VStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 10) {
                header
                HStack(alignment: .bottom) {
                    if style == .inline {
                        addMenu
                    }
                    textField(placeholder: style == .inline ? placeholder : "How can I help you today?")
                        .lineLimit(style == .inline ? 1...6 : 2...6)
                    if style == .inline {
                        micButton
                        toolsButton
                        sendButtons
                    }
                }
                if style == .large {
                    HStack {
                        addMenu
                        Spacer()
                        micButton
                        toolsButton
                        sendButtons
                    }
                }
            }
            .padding(8)
            .glassPanel(cornerRadius: 15)
            // A visible 1 pt edge, as in the reference app.
            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(Palette.chatBarBorder, lineWidth: 1) }
            .slashCommandMenu(slashMenu, text: $state.text, mentions: $state.mentions, focus: Binding(get: { focused }, set: { focused = $0 }))

            // The row under the box: the chat's machine on the left, the model on the right, as in the reference.
            HStack {
                if app.machinesAvailable { MachinePicker(chat: chat) }
                Spacer(minLength: 8)
                pickers
            }
            .lineLimit(1)
            .padding(.horizontal, 8)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { urls.forEach(upload) }
        }
        .background {
            Button("Upload or add files") { importing = true }
                .keyboardShortcut("u", modifiers: .command)
                .hidden()
        }
        .onDrop(of: [.fileURL], isTargeted: nil) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    if let url { Task { @MainActor in upload(url) } }
                }
            }
            return true
        }
        .onAppear { if state.focusHandedOver { refocus() } }
        .onDisappear {
            if state.isFocused { state.focusLeftAt = Date() }
            state.isFocused = false
            // Dictation still running when the chat is left: what was said goes into this chat's composer (it
            // belongs to the chat, not to this view), and the microphone and audio session are let go.
            if recorder.isRecording { Task { await toggleDictation() } }
        }
        .onChange(of: focused) { _, now in state.isFocused = now }
        .onChange(of: state.editing) { _, editing in if editing != nil { focused = true } }
        .onChange(of: state.quote) { _, quote in if quote != nil { focused = true } }
    }

    // MARK: Pieces

    /// Queued messages, the message being edited and attachments, above the text.
    @ViewBuilder var header: some View {
        if chat.isStreaming, chat.pendingQuestion == nil, TodoItem.hasActive(chat.todos) { TodoListView(todos: chat.todos) }
        if !chat.queued.isEmpty { queueList }
        if let editing = state.editing {
            HStack {
                Label("Editing your message", systemImage: "square.and.pencil")
                    .font(.caption)
                    .foregroundStyle(Palette.secondaryStyle)
                Spacer()
                Button("Cancel") {
                    state.editing = nil
                    state.text = ""
                    state.mentions = []
                }
                .font(.caption)
                .buttonStyle(HoverButtonStyle())
                .uiTestID("chat.editCancel")
                // Changes the question in place, with no new reply (Send asks again as a new version).
                Button("Save") {
                    let text = state.mentionedText
                    state.editing = nil
                    state.text = ""
                    state.mentions = []
                    Task { await chat.saveQuestion(editing, newText: text) }
                }
                .font(.caption)
                .buttonStyle(HoverButtonStyle())
                .disabled(!state.hasContent)
                .uiTestID("chat.editSave")
            }
            .id(editing.id)
        }
        if let quote = state.quote { quoteRow(quote) }
        if !state.mentions.isEmpty { SkillMentionChips(mentions: $state.mentions) }
        if !state.attachments.isEmpty { attachmentStrip }
    }

    /// The passage being replied to: a quote mark, two lines of it, and a way to drop it.
    private func quoteRow(_ quote: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "quote.opening")
                .font(.caption)
                .foregroundStyle(Palette.secondaryStyle)
                .padding(.top, 2)
            Text(quote)
                .font(.callout)
                .foregroundStyle(Palette.secondaryStyle)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("Remove Quote", systemImage: "xmark") { state.quote = nil }
                .labelStyle(.iconOnly)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Palette.secondaryStyle)
                .buttonStyle(HoverButtonStyle())
                .help("Remove Quote")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Palette.hover, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    func textField(placeholder: String) -> some View {
        #if os(iOS)
        // Return sends without the field ever ending editing, so the keyboard stays up and what's typed
        // right after Send lands in the field (see `ComposerTextView`).
        ComposerTextView(text: $state.text, isFocused: $focused, fontSize: look.bodySize,
                         lines: style == .inline ? 1...6 : 2...6,
                         onReturn: { returnPressed(hasMarkedText: $0) },
                         onKey: { slashMenu.handle($0, text: $state.text, mentions: $state.mentions, app: app) })
            .overlay(alignment: .topLeading) {
                if state.text.isEmpty {
                    Text(placeholder)
                        .font(.system(size: look.bodySize))
                        .foregroundStyle(ThemeStore.shared.theme.map { $0.secondaryText.opacity(0.8) } ?? Color(uiColor: .placeholderText))
                        .lineLimit(1)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(placeholder)
            .uiTestID("chat.field")
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, minHeight: ChatBarButtonStyle.size, alignment: .leading)
        #else
        TextField(placeholder, text: $state.text, axis: .vertical)
            .uiTestID("chat.field")
            .textFieldStyle(.plain)
            // A standard system font: its line height is measured right, so one line isn't clipped.
            .font(.system(size: look.bodySize))
            .foregroundStyle(Palette.primaryStyle)
            .padding(.horizontal, 7)
            .frame(maxWidth: .infinity, minHeight: ChatBarButtonStyle.size, alignment: .leading)
            .focused($focused)
            // Inside the Return handler below, so Return picks from the slash command list before it can send.
            .slashCommandKeys(slashMenu, text: $state.text, mentions: $state.mentions)
            .onSubmit { if app.sendWithReturn { send() } }
            .onKeyPress(.return, phases: .down) { press in
                if !app.sendWithReturn || press.modifiers.contains(.shift) { return .ignored }
                // The slash command list has rows: Return is its to handle (a message alone leaves it to Send).
                if !slashMenu.matches(state.text, app: app).isEmpty { return .ignored }
                // Return that confirms an input method's marked text (Japanese, Chinese, Korean) isn't Send.
                if let editor = NSApp.keyWindow?.firstResponder as? NSTextView, editor.hasMarkedText() { return .ignored }
                send()
                return .handled
            }
        #endif
    }

    #if os(iOS)
    /// Return in the field: picks from the `/` list when it has rows, sends when Return sends, else a new line.
    private func returnPressed(hasMarkedText: Bool) -> ComposerReturn {
        let action = ComposerReturn.action(hasMarkedText: hasMarkedText,
                                           listHasRows: !slashMenu.matches(state.text, app: app).isEmpty,
                                           sendWithReturn: app.sendWithReturn)
        switch action {
        case .pick: _ = slashMenu.handle(.pick, text: $state.text, mentions: $state.mentions, app: app)
        case .send: send()
        case .newline: break
        }
        return action
    }
    #endif

    /// Tool permissions, the model, its thinking level and how full the context is.
    var pickers: some View {
        HStack(spacing: 4) {
            if app.toolPermissionsEnabled { ApprovalModePicker() }
            ModelPicker(selection: $state.model, also: $state.also)
            EffortPicker(model: $state.model)
            contextRing
        }
    }

    /// The latest reply's usage against the model's window; a token-usage filter's status line fills in
    /// what the server leaves out. When neither reports, it estimates: what Open WebUI added to the latest
    /// prompt (tools, system, search results) plus the conversation's text and tool results at ~4 characters a token.
    /// Hidden until the chat has a reply, so a new chat shows no empty ring.
    @ViewBuilder var contextRing: some View {
        let path = chat.path
        let reply = path.last { !$0.isUser && ($0.contextTokens != nil || $0.contextFromStatus != nil) }
        let status = reply?.contextFromStatus
        let window = app.contextWindows[state.model] ?? app.models.first(where: { $0.id == state.model })?.contextWindow ?? status?.window
        if let used = status?.used ?? reply?.contextTokens {
            ContextRing(used: used, window: window)
        } else if path.contains(where: { !$0.isUser }) {
            let added = path.last { $0.contextBreakdown != nil }?.addedContextTokens ?? 0
            ContextRing(used: max(1, added + path.reduce(0) { $0 + $1.promptCharacters } / 4) + state.text.count / 4,
                        window: window, estimated: true)
        }
    }

    var addMenu: some View {
        PanelMenu(edge: .above, debugName: "add") {
            Button { importing = true } label: {
                Label {
                    HStack {
                        Text("Upload or add files")
                        Spacer(minLength: 16)
                        Text("⌘U").foregroundStyle(Palette.secondaryText)
                    }
                } icon: {
                    Image(systemName: "paperclip")
                }
            }
            // Fresh skills each time the menu opens (at most once a minute).
            .onAppear { Task { await app.loadSkillsIfStale() } }
            if !app.knowledge.isEmpty {
                PanelSubmenu("Use Knowledge", systemImage: "book") {
                    ForEach(app.knowledge) { base in
                        Button(base.name) { attach(base) }
                    }
                }
            }
            // Always shown, so there's a way to Workspace › Skills even before there are any.
            let on = chat.skillIds.intersection(app.skills.map(\.id)).count
            PanelSubmenu("Skills", systemImage: "wand.and.stars", detail: on > 0 ? "\(on) on" : nil) {
                ForEach(app.skills) { skill in
                    Button { chat.setSkill(skill.id, on: !chat.skillIds.contains(skill.id)) } label: {
                        HStack {
                            Text(skill.name)
                            Spacer(minLength: 16)
                            if chat.skillIds.contains(skill.id) {
                                Image(systemName: "checkmark").font(.system(size: 13, weight: .medium)).foregroundStyle(.tint)
                            }
                        }
                    }
                    .buttonStyle(PanelRowButtonStyle(keepsOpen: true))
                    .help(skill.description)
                    .accessibilityAddTraits(chat.skillIds.contains(skill.id) ? .isSelected : [])
                }
                if app.skills.isEmpty {
                    Text(app.skillsReady ? "No skills yet" : "Loading…")
                        .foregroundStyle(Palette.secondaryText)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .frame(minHeight: 32)
                }
                MenuDivider()
                Button("Manage Skills…", systemImage: "slider.horizontal.3") { app.openWorkspace(.skills) }
            }
        } label: {
            Image(systemName: "plus")
                .iconStyle()
        }
        // Asked for before the menu opens, so the Skills submenu has them.
        .task { await app.loadSkillsIfStale() }
        .menuStyle(.button)
        .buttonStyle(ChatBarButtonStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Add files and more")
        .accessibilityLabel("Add files or knowledge")
        .uiTestID("chat.add")
    }

    /// Dictation and voice side by side: the mic dictates, the chevron beside it opens the voice menu (Voice Mode).
    /// While dictation records or transcribes, the mic only stops it.
    var micButton: some View {
        HStack(spacing: 0) {
            Button(action: { Task { await toggleDictation() } }) {
                if transcribing {
                    ProgressView().controlSize(.small)
                } else if recorder.isRecording {
                    Image(systemName: "stop.circle.fill")
                        .iconStyle()
                        .foregroundStyle(.red)
                        .symbolEffect(.pulse)
                } else {
                    Image(systemName: "microphone").iconStyle()
                }
            }
            .buttonStyle(ChatBarButtonStyle())
            .help(recorder.isRecording ? "Stop dictation" : "Dictate")
            .accessibilityLabel(recorder.isRecording ? "Stop dictation" : "Dictate")
            .uiTestID("chat.mic")
            // The voice menu: Voice Mode, in Linda's menu style.
            PanelMenu(edge: .above, debugName: "voice") {
                Button("Voice Mode", systemImage: "waveform", action: onVoice)
                    .uiTestID("chat.voiceMode.open")
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(ChatBarButtonStyle(size: 18))
            .frame(height: ChatBarButtonStyle.size)
            .disabled(recorder.isRecording || transcribing)
            .help("Voice")
            .accessibilityLabel("Voice options")
            .uiTestID("chat.voiceMode")
        }
    }

    /// Messages waiting for the reply to finish, oldest first.
    private var queueList: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(queueCaption)
                    .font(.caption).foregroundStyle(Palette.secondaryText)
                Spacer()
                if chat.queueHeld && !chat.isStreaming {
                    Button("Send Now") { Task { await chat.sendNextQueued() } }.uiTestID("chat.sendNow")
                        .font(.caption).buttonStyle(HoverButtonStyle())
                }
            }
            ForEach(chat.queued) { item in
                HStack(spacing: 8) {
                    Group {
                        if item.state == .sending {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: item.state == .server ? "arrow.down.to.line" : "clock")
                        }
                    }
                    .font(.system(size: 11)).foregroundStyle(Palette.secondaryText)
                    .frame(width: 14)
                    .tip(item.state == .server ? "The reply reads it at its next step" : "Sends when the reply finishes")
                    Text(SkillMentions.readable(item.text, skills: app.skills)).font(look.labelFont).foregroundStyle(Palette.text).lineLimit(2)
                    if !item.attachments.isEmpty {
                        Image(systemName: "paperclip").font(.system(size: 11)).foregroundStyle(Palette.secondaryText)
                    }
                    Spacer(minLength: 4)
                    Button { Task { await chat.sendQueuedNow(item.id) } } label: {
                        Image(systemName: "arrow.forward").font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(HoverButtonStyle())
                    .disabled(item.state == .sending)
                    .tip(chat.isStreaming ? "Send now: stops the reply and sends this" : "Send now")
                    .accessibilityLabel("Send now")
                    .uiTestID("chat.queued.sendNow")
                    Button {
                        // Back into the composer to change it; it leaves the queue (and the server's).
                        Task { await chat.removeQueued(item) }
                        state.load(item.text, skills: app.skills)
                        state.attachments = item.attachments
                        focused = true
                    } label: { Image(systemName: "square.and.pencil").font(.system(size: 12)) }
                        .buttonStyle(HoverButtonStyle()).tip("Edit").uiTestID("chat.queued.edit")
                    Button { Task { await chat.removeQueued(item) } } label: { Image(systemName: "xmark").font(.system(size: 11)) }
                        .buttonStyle(HoverButtonStyle()).tip("Remove from queue").uiTestID("chat.queued.remove")
                }
                .uiTestContainer("chat.queued")
                .padding(.horizontal, 10).padding(.vertical, 7)
                .background(Palette.text.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }

    /// What the queue's heading says: where its messages wait.
    private var queueCaption: String {
        if chat.queued.allSatisfy({ $0.state != .local }) { return "Queued · the reply reads it at its next step" }
        return chat.queueHeld ? "Queued · paused" : "Queued · sends when the reply finishes"
    }

    /// Stop while a reply streams; Send once there's text (it queues while streaming).
    @ViewBuilder var sendButtons: some View {
        if chat.isStreaming {
            Button(action: {
                Task { await chat.stop() }
            }) {
                Image(systemName: "stop.fill")
                    .iconStyle()
            }
            .buttonStyle(ChatBarButtonStyle())
            .help("Stop")
            .accessibilityLabel("Stop")
            .uiTestID("chat.stop")
        }

        if (!state.text.isEmpty || !state.mentions.isEmpty) && !(chat.isStreaming && state.editing != nil) {
            Button(action: send) {
                Image(systemName: "arrow.turn.down.left")
                    .iconStyle()
            }
            .buttonStyle(ChatBarButtonStyle())
            .disabled(!canSend)
            .help(chat.isStreaming ? "Queue: sends when the reply finishes" : "Send")
            .accessibilityLabel(chat.isStreaming ? "Queue" : "Send")
            .uiTestID("chat.send")
        }
    }

    private var attachmentStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(state.attachments) { attachment in
                    HStack(spacing: 6) {
                        Image(systemName: attachment.kind == .collection ? "book" : "doc")
                        VStack(alignment: .leading, spacing: 0) {
                            Text(attachment.name).lineLimit(1).font(.callout)
                            switch attachment.status {
                            case .uploading: Text("Uploading…").font(.caption2).foregroundStyle(Palette.secondaryStyle)
                            case .processing: Text("Processing…").font(.caption2).foregroundStyle(Palette.secondaryStyle)
                            case .failed(let message): Text(message).font(.caption2).foregroundStyle(.red).lineLimit(1)
                            case .ready: EmptyView()
                            }
                        }
                        Button {
                            state.attachments.removeAll { $0.id == attachment.id }
                        } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(HoverButtonStyle(inset: 2))
                            .foregroundStyle(Palette.secondaryStyle)
                            .accessibilityLabel("Remove \(attachment.name)")
                            .tip("Remove")
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Palette.softFill, in: RoundedRectangle(cornerRadius: 10))
                }
            }
        }
    }

    // MARK: Actions

    private var canSend: Bool {
        state.hasContent
            && !state.model.isEmpty
            // A failed attachment blocks sending (it would be left out without a word): remove it to send.
            && !state.attachments.contains { $0.status != .ready }
    }

    private var activeToolCount: Int {
        let models = [state.model] + state.also
        let available = chat.toolAvailability(models: models)
        let builtIn = [available.codeInterpreter && chat.codeInterpreter, available.webSearch && chat.webSearch,
                       available.imageGeneration && chat.imageGeneration, chat.onePassword]
        return builtIn.filter { $0 }.count + chat.activeToolIds(models: models).count + chat.activeFilterIds(models: models).count
    }

    private func toolDetail(available: Bool, server: Bool) -> String? {
        if !server { return "Turned off on the server" }
        return available ? nil : "Turned off for a selected model"
    }

    /// Code interpreter, web search and plugins, each switched on for this chat (the machine has its own picker).
    var toolsButton: some View {
        Button(action: {
            showingTools.toggle()
        }) {
            Image(systemName: "slider.horizontal.3")
                .iconStyle()
        }
        .buttonStyle(ChatBarButtonStyle())
        .fixedSize()
        .help(activeToolCount > 0 ? "Tools (\(activeToolCount) on)" : "Tools")
        .accessibilityLabel("Tools")
        .uiTestID("chat.tools")
        .floatingPanel(isPresented: $showingTools, edge: .above, width: 330) { toolsPanel }
        .sheet(item: $valvesTarget) { ValvesSheet(target: $0) }
        .task { if app.tools.isEmpty && app.machines.isEmpty { await app.reloadTools() } }
    }

    /// Tools panel: one row per tool with its icon and a switch.
    @ViewBuilder private var toolsPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            let available = chat.toolAvailability(models: [state.model] + state.also)
            PanelToggleRow(title: "Code interpreter",
                           detail: chat.machineId != nil ? "The selected machine runs code" :
                               toolDetail(available: available.codeInterpreter, server: app.codeInterpreterAvailable),
                           isOn: Binding(get: { available.codeInterpreter && chat.codeInterpreter }, set: { chat.codeInterpreter = $0 }),
                           enabled: available.codeInterpreter) {
                Image(systemName: "chevron.left.forwardslash.chevron.right").font(.system(size: 13, weight: .light)).foregroundStyle(Palette.text)
            }
            PanelToggleRow(title: "Web search",
                           detail: toolDetail(available: available.webSearch, server: app.webSearchAvailable),
                           isOn: Binding(get: { available.webSearch && chat.webSearch }, set: { chat.webSearch = $0 }),
                           enabled: available.webSearch) {
                Image(systemName: "globe").font(.system(size: 15, weight: .light)).foregroundStyle(Palette.text)
            }
            PanelToggleRow(title: "Image generation",
                           detail: toolDetail(available: available.imageGeneration, server: app.imageGenerationAvailable),
                           isOn: Binding(get: { available.imageGeneration && chat.imageGeneration }, set: { chat.imageGeneration = $0 }),
                           enabled: available.imageGeneration) {
                Image(systemName: "photo").font(.system(size: 14, weight: .light)).foregroundStyle(Palette.text)
            }
            PanelToggleRow(title: "1Password",
                           detail: app.secrets.hasToken
                               ? "Lets this chat ask for secrets from \(app.secrets.vault). You approve each one."
                               : "Connect a vault in Settings → Secrets",
                           isOn: Binding(get: { chat.onePassword }, set: { chat.onePassword = $0 }),
                           enabled: app.secrets.hasToken) {
                Image(systemName: "key").font(.system(size: 15, weight: .light)).foregroundStyle(Palette.text)
            }

            // Every picked model's switchable filters, each once.
            let filters = ([state.model] + state.also).flatMap { id in app.models.first { $0.id == id }?.filters ?? [] }
                .reduce(into: [ModelFilter]()) { list, f in if !list.contains(where: { $0.id == f.id }) { list.append(f) } }
            if !filters.isEmpty {
                PanelDivider()
                PanelSectionLabel("Filters")
                ForEach(filters) { filter in
                    PanelToggleRow(title: filter.name, detail: Self.usefulDetail(filter.description),
                                   isOn: Binding(get: { chat.activeFilterIds(models: [state.model] + state.also).contains(filter.id) },
                                                 set: { chat.setFilter(filter.id, on: $0) }),
                                   settings: filter.hasUserValves ? { openValves(.init(collection: "functions", id: filter.id, name: filter.name)) } : nil) {
                        pluginIcon(filter.id, fallback: "line.3.horizontal.decrease", url: filter.icon)
                        .uiTestContainer("tools.icon.\(filter.id)")
                    }
                }
            }

            PanelDivider()
            PanelSectionLabel("Plugins")
            if app.tools.isEmpty {
                Text("No tools installed on the server")
                    .font(look.captionFont).foregroundStyle(Palette.secondaryText)
                    .padding(.horizontal, 10).padding(.vertical, 6)
            }
            ForEach(app.tools) { tool in
                PanelToggleRow(title: tool.name, detail: Self.usefulDetail(tool.description),
                               isOn: Binding(get: { chat.activeToolIds(models: [state.model] + state.also).contains(tool.id) },
                                             set: { chat.setTool(tool.id, on: $0) }),
                               settings: app.userValveTools.contains(tool.id) ? { openValves(.init(collection: "tools", id: tool.id, name: tool.name)) } : nil) {
                    pluginIcon(tool.id, fallback: "wrench.and.screwdriver", url: app.api.flatMap(tool.iconURL))
                        .uiTestContainer("tools.icon.\(tool.id)")
                }
            }

        }
    }

    /// A plugin's per-person settings, opened from its row; the panel closes so the sheet has the window.
    private func openValves(_ target: ValvesTarget) {
        showingTools = false
        valvesTarget = target
    }

    private func pluginIcon(_ id: String, fallback: String, url: URL? = nil) -> some View {
        RemoteIcon(url: url ?? CommunityIconCache.url(for: id), fallback: fallback)
            .frame(width: 20, height: 20)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    /// A description worth showing: real words, not placeholders like ">".
    static func usefulDetail(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.count > 3 && trimmed.contains(where: \.isLetter) ? trimmed : nil
    }

    /// Puts the focus back in the text field after Send, as the web app's composer keeps it (on iPhone and
    /// iPad the field never lets it go on Return; this covers Send tapped while the field had the focus).
    private func refocus() {
        focused = true
        state.isFocused = true
        Task { @MainActor in focused = true }
    }

    private func send() {
        guard canSend else { return }
        // Typing goes on in the field after Send.
        if focused || state.isFocused { refocus() }
        if chat.isStreaming {
            // Written while a reply is coming: wait in the queue.
            guard state.editing == nil else { return }
            chat.enqueue(state.outgoingText, attachments: state.attachments, model: state.model, also: state.also,
                         codeInterpreter: chat.codeInterpreter)
            state.text = ""
            state.quote = nil
            state.mentions = []
            state.attachments = []
            return
        }
        let text = state.editing == nil ? state.outgoingText : state.mentionedText
        let attachments = state.attachments
        let editing = state.editing
        state.text = ""
        state.quote = nil
        state.mentions = []
        state.attachments = []
        state.editing = nil
        Task {
            if let editing {
                await chat.edit(editing, newText: text, model: state.model, also: state.also, codeInterpreter: chat.codeInterpreter)
            } else {
                await chat.send(text, attachments: attachments, model: state.model, also: state.also,
                                codeInterpreter: chat.codeInterpreter)
            }
        }
    }

    private func attach(_ base: KnowledgeBase) {
        guard !state.attachments.contains(where: { $0.serverId == base.id }) else { return }
        state.attachments.append(Attachment(kind: .collection, name: base.name, serverId: base.id, status: .ready))
    }

    private func upload(_ url: URL) {
        let attachment = Attachment(kind: .file, name: url.lastPathComponent, status: .uploading)
        // Files and collections count, as in the web's list; a failed one isn't kept there, so it doesn't count.
        let attached = state.attachments.filter { if case .failed = $0.status { false } else { true } }.count
        state.attachments.append(attachment)
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // The admin's size and count limits, checked before anything is read or sent.
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            let asked = ([state.model] + state.also).compactMap { id in app.models.first { $0.id == id } }
            if let refusal = app.config?.uploadRefusal(size: size, attached: attached)
                ?? (APIClient.isImage(url) ? AIModel.imageRefusal(asked) : nil) {
                update(attachment.id) { $0.status = .failed(refusal) }
                return
            }
            await runUpload(attachment.id, url: url)
        }
    }

    private func runUpload(_ id: UUID, url: URL) async {
        guard let api = app.api else { return }
        do {
            // An HEIC photo goes up as a JPEG, which every model reads.
            let converted = await APIClient.uploadableImage(url)
            defer { if let converted { try? FileManager.default.removeItem(at: converted.deletingLastPathComponent()) } }
            let sent = converted ?? url
            let file = try await api.upload(sent)
            if APIClient.isImage(sent) {
                // Images skip document processing; the model gets them as pictures.
                update(id) { $0.serverId = file.id; $0.size = file.size; $0.contentType = APIClient.mimeType(for: sent) }
            } else {
                update(id) { $0.serverId = file.id; $0.size = file.size; $0.status = .processing }
                try await api.waitUntilProcessed(file.id)
            }
            update(id) { $0.status = .ready }
        } catch {
            update(id) { $0.status = .failed(error.localizedDescription) }
        }
    }

    private func update(_ id: UUID, _ change: (inout Attachment) -> Void) {
        guard let index = state.attachments.firstIndex(where: { $0.id == id }) else { return }
        change(&state.attachments[index])
    }

    private func toggleDictation() async {
        if recorder.isRecording {
            guard let url = recorder.stop(), let api = app.api else { return }
            transcribing = true
            defer { transcribing = false }
            do {
                let text = try await api.transcribe(url, language: app.userSettings.speechLanguage.isEmpty ? nil : app.userSettings.speechLanguage)
                state.text += (state.text.isEmpty ? "" : " ") + text
                focused = true
                // Settings › Voice: send what was said straight away.
                if app.userSettings.speechAutoSend, !text.isEmpty { send() }
            } catch {
                app.lastError = error.localizedDescription
            }
            try? FileManager.default.removeItem(at: url)
        } else {
            do { try await recorder.start() } catch { app.lastError = error.localizedDescription }
        }
    }
}


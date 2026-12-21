import SwiftUI

struct ChatView: View {
    @Environment(Look.self) private var look
    @Environment(AppModel.self) private var app
    let chat: ChatController

    /// The chat's composer lives with the chat, so a new chat keeps what was typed after Send when it
    /// reopens under its saved id, and the field can take focus back.
    private var composer: ComposerState { chat.composer }
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var showingVoice = false
    @State private var speech = SpeechPlayer()
    /// The chat bar's height, kept clear under the transcript.
    @State private var barHeight: CGFloat = 0
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    /// The sub-agents this chat's replies handed work to, with what the server says of them.
    private var subAgentThreads: [SubAgentThread] { chat.chatId == nil ? [] : SubAgentThread.threads(in: chat) }

    private var subAgentsPlacement: ToolbarItemPlacement {
        #if os(iOS)
        .topBarTrailing
        #else
        .primaryAction
        #endif
    }

    /// Opens the chat's sub-agents beside it (as the web app's Threads list), with how many still work.
    private var subAgentsButton: some View {
        let active = subAgentThreads.filter(\.isActive).count
        return Button {
            if app.openSubAgents?.parentChatId == chat.chatId, app.openSubAgents?.threadId == nil { app.openSubAgents = nil }
            else { app.showSubAgents() }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "text.append")
                if active > 0 { Text("\(active)").monospacedDigit() }
            }
        }
        .help(active > 0 ? "Sub-agents (\(active) working)" : "Sub-agents")
        .accessibilityLabel(active > 0 ? "Sub-agents, \(active) working" : "Sub-agents")
        .uiTestID("chat.subAgents")
    }

    #if os(macOS)
    /// Split View, as Open WebUI's Split screen: an empty pane beside the chat to drop another chat on;
    /// on again, it closes the pane.
    private var splitButton: some View {
        // A plain button that reads the panel each time (not a toolbar Toggle, whose own on/off can go stale
        // when the split closes some other way, as Open as Chat does).
        Button { app.toggleSplitView(onNewChat: chat.chatId == nil) } label: {
            Label("Split View", systemImage: "square.split.2x1")
                .foregroundStyle(app.isSplit ? Color.accentColor : Palette.secondaryText)
        }
        .accessibilityAddTraits(app.isSplit ? .isSelected : [])
        .help(app.isSplit ? "Close split view"
              : chat.chatId == nil ? "Split view: two new chats side by side" : "Split view: drop a chat beside this one")
        .uiTestID("chat.split")
    }
    #endif

    var body: some View {
        page
        .navigationTitle(chat.chatId == nil ? "" : chat.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbarTitleMenu {
            if let id = chat.chatId {
                chatActions(id)
            }
        }
        .toolbar {
            if !subAgentThreads.isEmpty {
                ToolbarItem(placement: subAgentsPlacement) { subAgentsButton }
            }
            #if os(macOS)
            ToolbarItem(placement: .primaryAction) { splitButton }
            #endif
        }
        #if os(iOS)
        .toolbar {
            if chat.chatId != nil {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("New Chat", systemImage: "square.and.pencil") {
                        app.newChat()
                    }
                }
            }
        }
        #endif
        .onChange(of: app.pendingComposerText, initial: true) { _, text in
            guard let text, chat.chatId == nil else { return }
            composer.restore(text, skills: app.skills)
            composer.attachments += app.pendingComposerAttachments
            app.pendingComposerText = nil
            app.pendingComposerAttachments = []
        }
        // Reading a reply aloud stops with the chat: its Stop button goes with this page.
        .onDisappear { speech.stop() }
        .task {
            if composer.model.isEmpty {
                composer.model = chat.path.last(where: { !$0.isUser })?.model ?? app.selectedModelId
            }
            // A model picked while the chat loaded stays picked.
            let before = composer.model
            await chat.load()
            if composer.model == before, let last = chat.path.last(where: { !$0.isUser })?.model {
                composer.model = last
                // A question last asked of several models asks them again.
                let asked = chat.path.last(where: { $0.isUser })?.models ?? []
                if asked.count > 1, asked.contains(last), composer.also.isEmpty {
                    composer.model = asked[0]
                    composer.also = Array(asked.dropFirst())
                }
            }
        }
        .onChange(of: app.selectedModelId) { _, new in if chat.isEmpty { composer.model = new } }
        .onChange(of: chat.streamingMessageId) { old, new in
            // Read finished replies aloud when that's switched on.
            guard app.autoReadReplies, let old, new == nil, !showingVoice,
                  let reply = chat.messages[old], let api = app.api else { return }
            Task { try? await speech.speak(reply.text, id: reply.id, api: api, voice: app.voice, rate: app.userSettings.playbackRate) }
        }
        .sheet(isPresented: $showingVoice) {
            VoiceModeView(chat: chat, model: composer.model, codeInterpreter: chat.codeInterpreter)
        }
        .alert("Rename Chat", isPresented: $renaming) {
            TextField("Title", text: $newTitle)
            Button("Rename") { if let id = chat.chatId { Task { await app.rename(id, to: newTitle) } } }
            Button("Cancel", role: .cancel) {}
        }
    }

    // MARK: Page

    private var isEmptyPage: Bool { chat.isEmpty && !chat.isLoading }

    /// The new chat's greeting or the conversation, with one chat bar over them that stays the same view
    /// when the first Send turns the page into the conversation: the large bar in the middle becomes the
    /// bar under the transcript with the same text field, so its focus and what's typed carry over.
    private var page: some View {
        let empty = isEmptyPage
        return ZStack(alignment: .bottom) {
            if empty {
                Color.clear
            } else {
                conversation
            }
            VStack(spacing: 0) {
                if empty {
                    // The greeting above the bar; it gives way when the keyboard leaves no room.
                    ViewThatFits(in: .vertical) {
                        greeting.frame(maxWidth: .infinity).padding(.bottom, 22)
                        Color.clear.frame(height: 0)
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
                bar(empty: empty)
                if empty {
                    // Ideas over Recents while both fit, then fewer of each, then Recents alone, then neither.
                    ViewThatFits(in: .vertical) {
                        suggestions(ideas: 6, recents: 4)
                        suggestions(ideas: 6, recents: 2)
                        suggestions(ideas: 4, recents: 2)
                        suggestions(ideas: 3, recents: 0)
                        if !app.recentChats.isEmpty {
                            recents(4).frame(maxWidth: Look.newChatComposerWidth).padding(.top, 22)
                        }
                        Color.clear.frame(height: 0)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
            // Room on each side on a new chat: the composer never runs to the window's edges
            // (on a phone, the usual margin, so the composer and greeting keep their width).
            .padding(.horizontal, empty ? (compact ? 16 : 72) : 0)
            .padding(.vertical, empty ? 40 : 0)
        }
    }

    /// The chat bar: large on a new chat, under the transcript once there's a conversation.
    private func bar(empty: Bool) -> some View {
        VStack(spacing: 6) {
            if !empty, let error = chat.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            ChatBar(style: empty ? .large : .inline, state: composer, chat: chat, onVoice: { showingVoice = true })
        }
        .frame(maxWidth: empty ? Look.newChatComposerWidth : look.composerWidth)
        .padding(empty ? [] : [.horizontal, .bottom])
        .frame(maxWidth: .infinity)
        .background(empty ? Color.clear : Palette.canvas)
        // The transcript fades out above the bar instead of running into it.
        .background(alignment: .top) {
            if !empty {
                LinearGradient(colors: [Palette.canvas.opacity(0), Palette.canvas], startPoint: .top, endPoint: .bottom)
                    .frame(height: 24)
                    .offset(y: -24)
                    .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
    }

    /// Whether the page is phone-narrow.
    private var compact: Bool {
        #if os(iOS)
        sizeClass == .compact
        #else
        false
        #endif
    }

    /// The logo beside the greeting on one line, as on the Mac; when that doesn't fit (a phone, a long
    /// name) the logo sits above it, the greeting a little smaller and on at most two lines.
    private var greeting: some View {
        let size: CGFloat = compact ? 30 : 40
        let logo = look.showGreetingIcon
            ? Image("Logo").resizable().scaledToFit().frame(width: size * 1.1, height: size * 1.1).foregroundStyle(Palette.primaryStyle)
                .accessibilityHidden(true)
            : nil
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                logo
                Text(app.greeting).font(look.display(size)).lineLimit(1).fixedSize()
            }
            VStack(spacing: 12) {
                logo
                Text(app.greeting).font(look.display(size)).multilineTextAlignment(.center)
                    .lineLimit(2).minimumScaleFactor(0.7)
            }
        }
    }

    /// Prompts that show what Linda can do, each with its feature's icon; one fills the composer.
    struct Idea: Identifiable {
        let icon: String
        let prompt: String
        var id: String { prompt }
    }

    static let ideas: [Idea] = [
        Idea(icon: DocumentKind.slides.icon, prompt: "Make a five-slide deck introducing a weekend hiking club"),
        Idea(icon: DocumentKind.document.icon, prompt: "Write a one-page doc with a packing list for a camping trip"),
        Idea(icon: "text.append", prompt: "Use sub-agents to compare three e-bikes under $2,000 in parallel"),
        Idea(icon: "alarm", prompt: "Every weekday at 8 AM, brief me on the top tech news"),
        Idea(icon: "server.rack", prompt: "On my machine, find the five largest files in my home folder"),
    ]

    private func suggestions(ideas count: Int, recents shown: Int) -> some View {
        VStack(spacing: 18) {
            ideas(count)
            if shown > 0, !app.recentChats.isEmpty { recents(shown) }
        }
        .frame(maxWidth: Look.newChatComposerWidth).padding(.top, 22)
    }

    private func ideas(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Ideas").font(look.captionFont).foregroundStyle(Palette.secondaryText).padding(.horizontal, 10).padding(.bottom, 4)
            ForEach(Self.ideas.prefix(count)) { idea in
                Button { composer.restore(idea.prompt, skills: app.skills) } label: {
                    HStack {
                        Image(systemName: idea.icon).foregroundStyle(Palette.secondaryText)
                            .frame(width: 20)
                        Text(idea.prompt).foregroundStyle(Palette.text).lineLimit(1)
                        Spacer()
                    }
                    .font(look.labelFont)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowHoverButtonStyle())
                .uiTestID("ideas.\(idea.icon)")
            }
        }
    }

    private func recents(_ count: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Recents").font(look.captionFont).foregroundStyle(Palette.secondaryText).padding(.horizontal, 10).padding(.bottom, 4)
            ForEach(app.recentChats.prefix(count)) { summary in
                Button { app.selection = .chat(summary.id) } label: {
                    HStack {
                        Image(systemName: "bubble.left").foregroundStyle(Palette.secondaryText)
                            .frame(width: 20)
                        Text(summary.title).foregroundStyle(Palette.text).lineLimit(1)
                        Spacer()
                        Text(Date(timeIntervalSince1970: TimeInterval(summary.updatedAt)),
                             format: .relative(presentation: .named, unitsStyle: .abbreviated))
                            .foregroundStyle(Palette.secondaryText)
                    }
                    .font(look.labelFont)
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(RowHoverButtonStyle())
                .uiTestID("recents.chat.\(summary.id)")
            }
        }
    }

    // MARK: Conversation

    var conversation: some View {
        ChatTranscript(chat: chat, composer: composer, speech: speech, scrollToEndToken: chat.scrollToEndToken) {
            // The chat bar itself is the page's, over this room, so it stays the same view as on a new chat.
            Color.clear.frame(height: barHeight).allowsHitTesting(false)
        }
        .overlay {
            if chat.isLoading {
                ProgressView()
            }
        }
    }

    // MARK: Toolbar

    /// The chat's actions, in the menu on its title: pin, rename, fork, archive and delete.
    @ViewBuilder func chatActions(_ id: String) -> some View {
        Button(
            app.isPinned(id) ? "Unpin" : "Pin",
            systemImage: app.isPinned(id) ? "pin.slash" : "pin"
        ) {
            Task { await app.togglePin(id) }
        }
        .keyboardShortcut("p", modifiers: [])
        Button("Rename…", systemImage: "pencil") {
            newTitle = chat.title
            renaming = true
        }
        .keyboardShortcut("r", modifiers: [])
        Button("Fork", systemImage: "arrow.triangle.branch") {
            Task { await app.fork(id) }
        }
        .keyboardShortcut("f", modifiers: [])
        Divider()
        Button(app.isArchived(id) ? "Unarchive" : "Archive", systemImage: "archivebox") {
            Task { await app.archive(id) }
        }
        .keyboardShortcut("a", modifiers: [])
        Button("Delete…", systemImage: "trash", role: .destructive) {
            app.deleteAsk = id
        }
        .keyboardShortcut(.delete, modifiers: [])
    }
}

struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var leading = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX + (leading ? 0 : (bounds.width - row.width) / 2)
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row { var indices: [Int] = []; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if !rows[rows.count - 1].indices.isEmpty, rows[rows.count - 1].width + spacing + size.width > width {
                rows.append(Row())
            }
            var row = rows[rows.count - 1]
            row.width += (row.indices.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
            rows[rows.count - 1] = row
        }
        return rows
    }
}

/// A plain row with a soft fill on hover.
struct RowHoverButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { RowHoverBody(configuration: configuration) }
    private struct RowHoverBody: View {
        let configuration: Configuration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .background(configuration.isPressed ? Palette.pressed : hovering ? Palette.hover : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .onHover { hovering = $0 }
        }
    }
}

/// Outlined pill with a soft fill on hover.
struct PillButtonStyle: ButtonStyle {
    var compact = false
    func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration, compact: compact)
    }

    private struct PillBody: View {
        let configuration: Configuration
        let compact: Bool
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.callout)
                .foregroundStyle(Palette.primaryStyle)
                .padding(.horizontal, compact ? 0 : 14).padding(.vertical, compact ? 0 : 7)
                .background(configuration.isPressed ? Palette.pressed : hovering ? Palette.hover : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(Palette.composerBorder))
                .contentShape(Capsule())
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}



import SwiftUI

/// One sub-agent's thread in the side panel: a back button and its title, every message it has,
/// and a chat bar that sends it a new message.
struct SubAgentThreadView: View {
    @Environment(AppModel.self) private var app
    @Environment(Look.self) private var look
    let thread: SubAgentThread
    let chat: ChatController
    /// Back to the list of sub-agents; nil for a chat opened beside the current one (split view).
    let back: (() -> Void)?

    /// The chat's own composer, as in the main column: what's typed survives the pane being rebuilt (a new chat
    /// here moving to its saved page when its first message saves it).
    private var composer: ComposerState { chat.composer }
    @State private var speech = SpeechPlayer()
    @State private var showingVoice = false

    private var title: String {
        if !thread.title.isEmpty, thread.title != "Sub-agent" || chat.title == "New chat" { return thread.title }
        return chat.title
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .background(Palette.canvas)
                .zIndex(1)
            // The main chat's own transcript and column, so the thread reads like any chat.
            ChatTranscript(chat: chat, composer: composer, speech: speech, scrollToEndToken: chat.path.count) {
                VStack(spacing: 6) {
                    if let error = chat.lastError {
                        Text(error).font(.caption).foregroundStyle(.red)
                    }
                    InlineChatBar(state: composer, chat: chat, placeholder: back == nil ? "Reply" : "Reply in thread",
                          onVoice: { showingVoice = true })
                }
                .padding([.horizontal, .bottom])
                .frame(maxWidth: .infinity)
                .background(Palette.canvas)
            }
            .overlay { if chat.isLoading { ProgressView() } }
            // Rows scrolled past the top stop under the header instead of drawing over it.
            .clipped()
        }
        .task {
            let picked = !composer.model.isEmpty
            if !picked { composer.model = thread.modelId ?? app.selectedModelId }
            await chat.load()
            if !picked, let last = chat.path.last(where: { !$0.isUser })?.model { composer.model = last }
        }
        .onChange(of: chat.handedBack, initial: true) { _, back in
            guard let back else { return }
            composer.restore(back.text, skills: app.skills)
            composer.attachments += back.attachments
            chat.handedBack = nil
        }
        .task(id: thread.isActive) {
            // A sub-agent saves its work as it goes: keep the thread current until it's done.
            guard thread.isActive else { await chat.load(); return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if chat.streamingMessageId == nil { await chat.load() }
            }
        }
        .sheet(isPresented: $showingVoice) {
            VoiceModeView(chat: chat, model: composer.model, codeInterpreter: chat.codeInterpreter)
        }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if let back {
                Button(action: back) { Image(systemName: "chevron.left") }
                    .buttonStyle(IconButtonStyle())
                    .tip("All sub-agents")
                    .accessibilityLabel("Back to all sub-agents")
                    .keyboardShortcut("[", modifiers: .command)
                SubAgentStatusIcon(status: thread.status)
            } else {
                Color.clear.frame(width: 4, height: 1)
            }
            Text(title)
                .font(look.uiFont)
                .foregroundStyle(Palette.secondaryText)
                .lineLimit(1)
            Spacer(minLength: 8)
            Menu {
                if !thread.id.isEmpty {
                    Button("Open as Chat", systemImage: "scope") { app.selection = .chat(thread.id) }
                        .uiTestID("panel.openAsChat")
                }
                Button("Reload", systemImage: "arrow.clockwise") { Task { await chat.load() } }
                Divider()
                Button("Close Panel", systemImage: "xmark") { app.openSubAgents = nil }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(IconButtonStyle())
            .fixedSize()
            .tip("More")
            .accessibilityLabel("More")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

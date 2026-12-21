import SwiftUI

extension SettingsPane {
    var title: String {
        switch self {
        case .account: "Account"
        case .server: "Server"
        case .secrets: "Secrets"
        case .general: "General"
        case .appearance: "Appearance"
        case .reader: "Reader"
        case .slides: "Slides"
        case .docs: "Docs"
        case .personalization: "Personalization"
        case .voice: "Voice"
        case .notifications: "Notifications"
        case .quickAsk: "Quick Ask"
        case .models: "Models"
        case .prompts: "Prompts"
        case .skills: "Skills"
        case .tools: "Tools"
        case .functions: "Functions"
        case .integrations: "Integrations"
        case .subagents: "Sub-agents"
        case .authoring: "Model authoring"
        case .archived: "Archived chats"
        case .data: "Data controls"
        }
    }
    var icon: String {
        switch self {
        case .account: "person"
        case .server: "server.rack"
        case .secrets: "key"
        case .general: "gearshape"
        case .appearance: "paintpalette"
        case .reader: "doc.plaintext"
        case .slides: "rectangle.on.rectangle.angled"
        case .docs: "doc.richtext"
        case .personalization: "sparkles"
        case .voice: "waveform"
        case .notifications: "bell"
        case .quickAsk: "bolt"
        case .models: "cpu"
        case .prompts: "text.bubble"
        case .skills: "wand.and.stars"
        case .tools: "wrench.and.screwdriver"
        case .functions: "function"
        case .integrations: "server.rack"
        case .subagents: "text.append"
        case .authoring: "lock.shield"
        case .archived: "archivebox"
        case .data: "externaldrive"
        }
    }
    /// Words a search in the settings nav matches.
    var keywords: String {
        switch self {
        case .account: "account profile name bio gender birth date email role password api key log out sign out"
        case .server: "server address url open webui version connection live updates admin"
        case .secrets: "secrets 1password vault service account token api key op password"
        case .general: "general default model send return code interpreter title tags follow-up suggestions web search copy clipboard check for updates automatic downloads automatically download and install updates version build sparkle"
        case .appearance: "appearance theme themes colors dark light mode accent color font serif text size width spacing bubbles greeting dusk neon caduceus workbench ember tide phosphor parchment"
        case .reader: "reader view theme sepia font zoom text size summarize article"
        case .slides: "slides slide deck presentation themes theme default colors fonts brand palette"
        case .docs: "docs documents document report page themes theme default colors fonts house style"
        case .personalization: "personalization system prompt instructions custom memory memories remember"
        case .voice: "voice audio speech read aloud language dictation transcription playback speed auto-send"
        case .notifications: "notifications notify alert sound reply finished"
        case .quickAsk: "quick ask floating bar shortcut screenshot model folder"
        case .models: "models context window length size tokens num_ctx parameters temperature top_p top_k max tokens seed stop penalty function calling advanced"
        case .prompts: "workspace prompts slash commands / templates"
        case .skills: "workspace skills $ skill.md instructions manage"
        case .tools: "workspace tools plugins install community discover valves python"
        case .functions: "admin functions plugins pipe filter action install community discover valves"
        case .integrations: "admin integrations tool servers mcp openapi external tools connections"
        case .subagents: "sub-agents subagents delegate delegation routing models parallel background admin"
        case .authoring: "model authoring create tool skill manage model builtin security admin workspace"
        case .archived: "archived chats restore unarchive delete"
        case .data: "data controls export import archive all delete all shared links files uploads"
        }
    }
    /// As Open WebUI lays them out: the user's settings, then the Workspace's Prompts, Skills and Tools, then the
    /// Admin Panel's Functions and settings (Integrations' tool servers, Sub-agents, model authoring), then data.
    static let groups: [[SettingsPane]] = [[.account, .server, .secrets],
                                           [.general, .appearance, .personalization, .reader, .slides, .docs, .voice, .notifications, .quickAsk, .models],
                                           [.prompts, .skills, .tools],
                                           [.functions, .integrations, .subagents, .authoring], [.archived, .data]]

    /// Admin Panel panes: only for admins, as in Open WebUI.
    static let adminOnly: Set<SettingsPane> = [.functions, .integrations, .subagents, .authoring]

    /// Panes this user can open.
    static func groups(isAdmin: Bool) -> [[SettingsPane]] {
        groups.map { $0.filter { (isAdmin || !adminOnly.contains($0)) && $0.onThisPlatform } }.filter { !$0.isEmpty }
    }

    /// Quick Ask is the Mac's floating bar; iPhone has none.
    var onThisPlatform: Bool {
        #if os(macOS)
        true
        #else
        self != .quickAsk
        #endif
    }

    /// The plugins or workspace list this pane shows, if it's one.
    var pluginsFilter: PluginsView.Filter? {
        switch self {
        case .prompts: .prompts
        case .skills: .skills
        case .tools: .tools
        case .functions: .functions
        case .integrations: .servers
        default: nil
        }
    }
}

/// Settings: a centered sheet with a nav on the left (macOS), a list of panes on iPhone.
struct SettingsView: View {
    @Environment(AppModel.self) private var app
    @Environment(Look.self) private var look
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            SheetHeader(title: "Settings", id: "settings") { dismiss() }
            Divider()
            HStack(spacing: 0) {
                nav.frame(width: 220)
                Divider()
                ScrollView {
                    if let error = app.userSettings.lastError {
                        SettingsNotice(text: error) { app.userSettings.lastError = nil }
                            .padding(.horizontal, 18).padding(.top, 14)
                    }
                    pane(app.settingsPane)
                        .uiTestContainer("settings.pane.\(app.settingsPane.rawValue)")
                        .padding(.horizontal, 18).padding(.vertical, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .id(app.settingsPane)
            }
        }
        // As tall as the window allows up to what shows most panes and the whole nav without scrolling; the nav
        // and the pane scroll inside it when it's shorter.
        .frame(width: 900)
        .frame(minHeight: 480, idealHeight: 760, maxHeight: 760)
        .background(Palette.canvas)
        #else
        List {
            if let error = app.userSettings.lastError {
                Section {
                    SettingsNotice(text: error) { app.userSettings.lastError = nil }
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
            }
            ForEach(SettingsPane.groups(isAdmin: app.user?.role == "admin"), id: \.self) { group in
                Section {
                    ForEach(group) { pane in
                        NavigationLink { self.pane(pane).navigationTitle(pane.title) } label: {
                            Label(pane.title, systemImage: pane.icon)
                        }
                    }
                }
            }
        }
        .navigationTitle("Settings")
        .toolbar {
            ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
        }
        #endif
    }

    @ViewBuilder private func pane(_ pane: SettingsPane) -> some View {
        switch pane {
        case .account: AccountSettings()
        case .server: ServerSettings()
        case .secrets: SecretsSettings()
        case .general: GeneralSettings()
        case .appearance: AppearanceSettings()
        case .reader: ReaderSettings()
        case .slides: SlideSettings()
        case .docs: DocSettings()
        case .personalization: PersonalizationSettings()
        case .voice: VoiceSettings()
        case .notifications: NotificationSettings()
        case .quickAsk:
            #if os(macOS)
            QuickAskSettings()
            #else
            EmptyView()
            #endif
        case .models: ModelSettings()
        case .subagents: SubAgentSettings()
        case .authoring: AuthoringSettings()
        case .prompts, .skills, .tools, .functions, .integrations: PluginsView(filter: pane.pluginsFilter!)
        case .archived: ArchivedChatsView()
        case .data: DataSettings()
        }
    }

    #if os(macOS)
    /// The search field over the panes' list, which scrolls inside the sheet when it's taller than the sheet
    /// (an admin's 24 panes are), with the pane that's open scrolled into view.
    private var nav: some View {
        @Bindable var app = app
        return VStack(alignment: .leading, spacing: 0) {
            PageSearchField(text: $query).padding([.horizontal, .top], 16).padding(.bottom, 8)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(filteredGroups.enumerated()), id: \.offset) { index, group in
                            if index > 0 { Divider().padding(.horizontal, 10).padding(.vertical, 8) }
                            ForEach(group) { pane in
                                navRow(pane).id(pane)
                            }
                        }
                    }
                    .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 16)
                }
                .scrollIndicators(.automatic)
                .onAppear { proxy.scrollTo(app.settingsPane, anchor: .center) }
                .onChange(of: app.settingsPane) { _, pane in withAnimation { proxy.scrollTo(pane) } }
            }
        }
    }

    private func navRow(_ pane: SettingsPane) -> some View {
        Button { app.settingsPane = pane } label: {
            HStack(spacing: 12) {
                Image(systemName: pane.icon).fontWeight(.light).frame(width: 18)
                Text(pane.title)
                Spacer()
            }
            .font(look.uiFont)
            .foregroundStyle(Palette.text)
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(app.settingsPane == pane ? Palette.selection.opacity(0.7) : .clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(HoverButtonStyle(inset: 0, cornerRadius: 8))
        .accessibilityAddTraits(app.settingsPane == pane ? .isSelected : [])
        .uiTestID("settings.nav.\(pane.rawValue)")
    }

    private var filteredGroups: [[SettingsPane]] {
        let groups = SettingsPane.groups(isAdmin: app.user?.role == "admin")
        guard !query.isEmpty else { return groups }
        let q = query.lowercased()
        return groups
            .map { $0.filter { $0.title.lowercased().contains(q) || $0.keywords.contains(q) } }
            .filter { !$0.isEmpty }
    }
    #endif
}

// MARK: - Building blocks

/// A pane: a scrolling column of groups on macOS, a grouped Form on iPhone.
struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 30) { content }
        #else
        Form { content }
        #endif
    }
}

struct SettingsGroup<Content: View>: View {
    @Environment(Look.self) private var look
    let title: String?
    @ViewBuilder var content: Content
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title).font(Look.font(Look.baseUISize + 1, weight: 500)).foregroundStyle(Palette.text)
                    .padding(.bottom, 6)
            }
            Group(subviews: content) { rows in
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider() }
                    row
                }
            }
        }
        #else
        if let title { Section(title) { content } } else { Section { content } }
        #endif
    }
}

/// A title with an optional tag and gray description, and a control on the right.
struct SettingRow<Control: View>: View {
    @Environment(Look.self) private var look
    let title: String
    var tag: String? = nil
    var detail: String? = nil
    @ViewBuilder var control: Control

    init(_ title: String, tag: String? = nil, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.tag = tag
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title).font(look.uiFont).foregroundStyle(Palette.text)
                    if let tag {
                        Text(tag).font(look.captionFont).foregroundStyle(Palette.secondaryText)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(PageMetrics.cardFill, in: RoundedRectangle(cornerRadius: 5))
                    }
                }
                if let detail {
                    Text(detail).font(look.uiFont).foregroundStyle(Palette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control
        }
        #if os(macOS)
        .padding(.vertical, 14)
        #endif
    }
}

/// The light gray "Edit" style button used on the right of rows; darker on hover and press.
struct SettingButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { SettingButtonBody(configuration: configuration) }

    private struct SettingButtonBody: View {
        @Environment(Look.self) private var look
        @Environment(\.isEnabled) private var isEnabled
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(look.uiFont)
                .foregroundStyle(configuration.role == .destructive ? Color.red : Palette.text)
                .opacity(isEnabled ? 1 : 0.45)
                .padding(.horizontal, 12).frame(height: 30)
                .background(configuration.isPressed ? Palette.text.opacity(0.12) : hovering ? PageMetrics.cardHover : PageMetrics.cardFill,
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .contentShape(Rectangle())
                .onHover { hovering = isEnabled && $0 }
                .animation(.easeOut(duration: 0.12), value: hovering)
        }
    }
}

/// A dismissible line of text above a pane, for a setting that couldn't be saved.
struct SettingsNotice: View {
    @Environment(Look.self) private var look
    let text: String
    var dismiss: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            Text(text).font(look.uiFont).foregroundStyle(Palette.text).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button { dismiss() } label: { Image(systemName: "xmark") }
                .buttonStyle(HoverButtonStyle()).foregroundStyle(Palette.secondaryText)
                .accessibilityLabel("Dismiss").tip("Dismiss")
        }
        .padding(.horizontal, 12).padding(.vertical, 10)
        .background(PageMetrics.cardFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Panes

private struct GeneralSettings: View {
    #if os(macOS)
    @EnvironmentObject private var updater: AppUpdater
    #endif
    @Environment(AppModel.self) private var app
    @AppStorage("menubar.enabled") private var menuBarItem = true
    @AppStorage("documents.enabled") private var documents = true

    var body: some View {
        @Bindable var app = app
        @Bindable var prefs = app.userSettings
        SettingsPage {
            SettingsGroup("Chats") {
                SettingRow("Default model", detail: "Used for new chats.") {
                    ModelPicker(selection: $app.selectedModelId, inForm: true)
                }
                #if os(macOS)
                SettingRow("Send with Return", detail: "Press Shift-Return for a new line.") {
                    Toggle("Send with Return", isOn: $app.sendWithReturn).labelsHidden().toggleStyle(.switch)
                }
                #endif
                SettingRow("Code interpreter", detail: "Turn it on for new chats when available and no machine is selected.") {
                    Toggle("Code interpreter", isOn: $app.codeInterpreterDefault).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Web search", detail: "Turn it on for new chats when available.") {
                    Toggle("Web search", isOn: $app.webSearchDefault).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Image generation", detail: "Turn it on for new chats when available.") {
                    Toggle("Image generation", isOn: $app.imageGenerationDefault).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Documents and slides", detail: "Let the model write documents and slide decks that open beside the chat.") {
                    Toggle("Documents and slides", isOn: $documents).labelsHidden().toggleStyle(.switch)
                        .onChange(of: documents) { _, on in if on { Task { await app.reloadTools() } } }
                }
                SettingRow("Auto-copy replies", detail: "Copy each finished reply to the clipboard.") {
                    Toggle("Auto-copy replies", isOn: $prefs.responseAutoCopy).labelsHidden().toggleStyle(.switch)
                }
            }
            SettingsGroup("Generated for you") {
                SettingRow("Chat titles", tag: "Server", detail: "Name new chats from their first messages.") {
                    Toggle("Chat titles", isOn: $prefs.titleAuto).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Tags", tag: "Server", detail: "Tag new chats by topic.") {
                    Toggle("Tags", isOn: $prefs.autoTags).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Follow-up suggestions", tag: "Server", detail: "Suggest questions to ask next under the latest reply.") {
                    Toggle("Follow-up suggestions", isOn: $prefs.autoFollowUps).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Insert follow-ups", tag: "Server", detail: "Clicking a follow-up puts it in the message field instead of sending it.") {
                    Toggle("Insert follow-ups", isOn: $prefs.insertFollowUpPrompt).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Keep follow-ups", tag: "Server", detail: "Keep follow-ups under earlier replies; one sent there starts a branch.") {
                    Toggle("Keep follow-ups", isOn: $prefs.keepFollowUpPrompts).labelsHidden().toggleStyle(.switch)
                }
            }
            #if os(macOS)
            SettingsGroup("Updates") {
                SettingRow("Linda \(updater.version)", detail: updater.status) {
                    Button("Check for Updates…") { updater.checkForUpdates() }
                        .buttonStyle(SettingButtonStyle()).disabled(!updater.canCheckForUpdates)
                }
                SettingRow("Automatically check for updates") {
                    Toggle("Automatically check for updates", isOn: $updater.automaticallyChecksForUpdates)
                        .labelsHidden().toggleStyle(.switch).disabled(!updater.isConfigured)
                }
                SettingRow("Automatically download and install updates") {
                    Toggle("Automatically download and install updates", isOn: $updater.automaticallyDownloadsUpdates)
                        .labelsHidden().toggleStyle(.switch).disabled(!updater.automaticallyChecksForUpdates)
                }
            }
            SettingsGroup("Screenshot and ask") {
                SettingRow("Menu bar item", detail: "Ask about part of your screen from anywhere. Shortcut: \(QuickAsk.shortcut). The first capture asks for Screen Recording permission.") {
                    Toggle("Menu bar item", isOn: $menuBarItem).labelsHidden().toggleStyle(.switch)
                        .onChange(of: menuBarItem) { _, on in QuickAsk.shared.setMenuBarItem(on) }
                }
            }
            #endif
        }
    }
}

private struct AppearanceSettings: View {
    @Environment(AppModel.self) private var app
    @Environment(Look.self) private var look
    @AppStorage(StreamPace.key) private var streamPace = StreamPace.natural

    var body: some View {
        @Bindable var app = app
        @Bindable var look = look
        SettingsPage {
            SettingsGroup("Preview") { AppearancePreview() }
            SettingsGroup("Theme") {
                AppThemePicker()
                // A theme is light or dark by itself, and has its own accent.
                SettingRow("Mode", detail: look.theme.map { "\($0.name) is a \($0.scheme == .dark ? "dark" : "light") theme. Choose System to pick a mode." }
                           ?? "Follow the system, or always light or dark.") {
                    Picker("Mode", selection: $app.appearance) {
                        Text("System").tag("system")
                        Text("Light").tag("light")
                        Text("Dark").tag("dark")
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                    .disabled(look.theme != nil)
                }
                if look.theme == nil {
                SettingRow("Accent color", detail: "Buttons, links and citation markers.") {
                    HStack(spacing: 8) {
                        ForEach(Look.swatches) { swatch in
                            let color = Color(hex: swatch.hex) ?? Color("AccentColor")
                            Button { look.accentHex = swatch.hex } label: {
                                Circle().fill(color).frame(width: 20, height: 20)
                                    .overlay {
                                        if look.accentHex.uppercased() == swatch.hex.uppercased() {
                                            Image(systemName: "checkmark").font(.caption2.bold()).foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .tip(swatch.name)
                            .accessibilityLabel(swatch.name)
                        }
                        ColorPicker("Custom", selection: Binding(
                            get: { look.accent },
                            set: { look.accentHex = $0.hexString }
                        ), supportsOpacity: false)
                        .labelsHidden()
                        .tip("Custom color")
                    }
                }
                }
            }
            SettingsGroup("Text") {
                SettingRow("Reply font", detail: "The typeface for replies.") {
                    Picker("Reply font", selection: $look.replyFont) {
                        ForEach(Look.FontStyle.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                SettingRow("Heading font", detail: "Page titles, the greeting and reply headings.") {
                    Picker("Heading font", selection: $look.headingFont) {
                        ForEach(Look.FontStyle.allCases.filter { $0 != .mono }) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                SettingRow("Text size", detail: "Scales chat text.") {
                    HStack {
                        Image(systemName: "textformat.size.smaller").foregroundStyle(Palette.secondaryStyle)
                        Slider(value: $look.textScale, in: 0.85...1.4, step: 0.05).frame(width: 160)
                        Image(systemName: "textformat.size.larger").foregroundStyle(Palette.secondaryStyle)
                    }
                }
            }
            SettingsGroup("Layout") {
                SettingRow("Conversation width") {
                    Picker("Conversation width", selection: $look.width) {
                        ForEach(Look.Width.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                SettingRow("Spacing") {
                    Picker("Spacing", selection: $look.density) {
                        ForEach(Look.Density.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                SettingRow("Reply speed", detail: "How quickly words appear while a reply streams.") {
                    Picker("Reply speed", selection: $streamPace) {
                        ForEach(StreamPace.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                SettingRow("Message bubbles", detail: "Show your messages in bubbles.") {
                    Toggle("Message bubbles", isOn: $look.userBubbles).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Greeting icon", detail: "Show an icon next to the greeting.") {
                    Toggle("Greeting icon", isOn: $look.showGreetingIcon).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Collapse intermediate steps", detail: "Fold thinking and tool calls into one line above the answer.") {
                    Toggle("Collapse intermediate steps", isOn: $look.collapseSteps).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Always expand details", detail: "Open thinking and tool details by default.") {
                    Toggle("Always expand details", isOn: $look.expandDetails).labelsHidden().toggleStyle(.switch)
                }
                SettingRow("Restore defaults", detail: "Put every appearance setting back.") {
                    Button("Restore") { look.reset(); app.appearance = "system" }.buttonStyle(SettingButtonStyle())
                }
            }
        }
    }
}

/// A tiny conversation rendered with the current settings.
private struct AppearancePreview: View {
    @Environment(Look.self) private var look

    var body: some View {
        VStack(alignment: .leading, spacing: look.density.messageSpacing * 0.6) {
            Text("Can you summarize this in two lines?")
                .font(look.plainFont)
                .padding(.horizontal, look.userBubbles ? 12 : 0).padding(.vertical, look.userBubbles ? 8 : 0)
                .background(look.userBubbles ? AnyShapeStyle(Palette.userBubble) : AnyShapeStyle(.clear),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
            Text("Summary").font(look.heading(3))
            Text("The report finds usage doubled this quarter. Most of the growth came from **Search**, with Plugins close behind.")
                .font(look.readingFont)
                .exactLineHeight(look.lineHeight, fontSize: look.bodySize)
            HStack {
                Button("Regenerate", systemImage: "arrow.clockwise") {}
                Spacer()
                Text("Accent").foregroundStyle(look.accent)
            }
            .font(.callout)
            .buttonStyle(.bordered)
        }
        .padding(.vertical, 6)
    }
}

private struct VoiceSettings: View {
    @Environment(AppModel.self) private var app
    @State private var voices: [(id: String, name: String)] = []

    var body: some View {
        @Bindable var app = app
        @Bindable var prefs = app.userSettings
        SettingsPage {
            SettingsGroup("Reading aloud") {
                SettingRow("Voice", tag: "Server", detail: "Uses your Open WebUI server's speech.") {
                    if voices.isEmpty {
                        TextField("Voice", text: $app.voice, prompt: Text("Server default"))
                            .textFieldStyle(.roundedBorder).frame(width: 200).labelsHidden()
                    } else {
                        Picker("Voice", selection: $app.voice) {
                            Text("Server default").tag("")
                            if !app.voice.isEmpty, !voices.contains(where: { $0.id == app.voice }) {
                                Text(app.voice).tag(app.voice)
                            }
                            ForEach(voices, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden().frame(maxWidth: 220)
                    }
                }
                SettingRow("Speed", detail: "How fast replies are read.") {
                    HStack(spacing: 10) {
                        Slider(value: $prefs.playbackRate, in: 0.5...2, step: 0.25).frame(width: 160)
                        Text(prefs.playbackRate.formatted(.number.precision(.fractionLength(0...2))) + "×")
                            .monospacedDigit().foregroundStyle(Palette.secondaryText).frame(width: 40, alignment: .trailing)
                    }
                }
                SettingRow("Read replies aloud", tag: "Server", detail: "Speak each new reply automatically.") {
                    Toggle("Read replies aloud", isOn: $app.autoReadReplies).labelsHidden().toggleStyle(.switch)
                }
            }
            SettingsGroup("Dictation") {
                SettingRow("Language", tag: "Server", detail: "The language you speak, as a code such as en or de. Leave empty to detect it.") {
                    TextField("Language", text: $prefs.speechLanguage, prompt: Text("Detect"))
                        .textFieldStyle(.roundedBorder).frame(width: 120).labelsHidden()
                }
                SettingRow("Send after dictation", tag: "Server", detail: "Send your message as soon as it's transcribed.") {
                    Toggle("Send after dictation", isOn: $prefs.speechAutoSend).labelsHidden().toggleStyle(.switch)
                }
            }
        }
        .task { voices = (try? await app.api?.voices()) ?? [] }
    }
}

private struct ServerSettings: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        SettingsPage {
            SettingsGroup("Server") {
                SettingRow("Address") { value(app.serverURL?.absoluteString) }
                SettingRow("Open WebUI version") { value(app.config?.version) }
                SettingRow("Live updates", detail: "Streaming replies and sidebar changes.") {
                    value(app.socket.isConnected ? "Connected" : "Reconnecting…")
                }
                SettingRow("Refresh", detail: refreshDetail) {
                    Button { Task { await app.refresh() } } label: {
                        if app.isRefreshing { ProgressView().controlSize(.small) } else { Text("Refresh") }
                    }
                    .buttonStyle(SettingButtonStyle())
                    .disabled(app.isRefreshing)
                }
                if let url = app.serverURL {
                    SettingRow("Admin panel", detail: "Manage models, users and server settings in Open WebUI.") {
                        Link("Open", destination: url.appending(path: "admin")).buttonStyle(SettingButtonStyle())
                    }
                }
            }
        }
    }
}

private extension ServerSettings {
    var refreshDetail: String {
        var parts = ["Reload models, plugins and Open Terminal from the server."]
        #if os(macOS)
        parts.append("⌘R.")
        #endif
        if let last = app.lastRefresh { parts.append("Last refreshed " + last.formatted(.relative(presentation: .named)) + ".") }
        return parts.joined(separator: " ")
    }
}

func value(_ text: String?) -> some View {
    Text(text ?? "–").foregroundStyle(Palette.secondaryText).textSelection(.enabled).lineLimit(1)
}

/// The shared 1Password vault: connect with a service-account token, browse item references, and point settings at them.
private struct SecretsSettings: View {
    @Environment(AppModel.self) private var app
    @State private var token = ""
    @State private var expanded: String?
    @State private var keyCheck: String?
    @State private var copiedRef: String?

    private var secrets: Secrets { app.secrets }

    var body: some View {
        @Bindable var secrets = app.secrets
        SettingsPage {
            SettingsGroup("1Password") {
                #if os(macOS)
                SettingRow("Vault", detail: "The vault shared with Linda. Its service account should only be able to read this vault.") {
                    TextField("Vault name", text: $secrets.vault)
                        .textFieldStyle(.roundedBorder).frame(width: 160)
                        .onSubmit { Task { await secrets.refresh() } }
                }
                if secrets.hasToken {
                    SettingRow("Service account", detail: statusDetail) {
                        HStack {
                            Button("Check") { Task { await secrets.refresh() } }.buttonStyle(SettingButtonStyle())
                            Button("Remove", role: .destructive) { secrets.disconnect() }.buttonStyle(SettingButtonStyle())
                        }
                    }
                } else {
                    SettingRow("Service account token", detail: "Paste the token from 1Password → Developer → Service Accounts. It's kept in this Mac's Keychain and isn't shown again.") {
                        HStack {
                            SecureField("ops_…", text: $token).textFieldStyle(.roundedBorder).frame(width: 200)
                            Button("Connect") { Task { await secrets.connect(token: token); token = "" } }
                                .buttonStyle(SettingButtonStyle()).disabled(token.isEmpty)
                        }
                    }
                }
                if Secrets.opPath == nil {
                    SettingRow("1Password CLI", detail: "Linda uses the op command-line tool. Install it with Homebrew: brew install 1password-cli") {
                        value("Not installed")
                    }
                }
                #else
                SettingRow("Vault", detail: "Connect the vault in Linda on your Mac. Values it looks up sync here through iCloud Keychain.") {
                    value(secrets.vault)
                }
                #endif
            }
            SettingsGroup("Use secrets") {
                SettingRow("Open WebUI API key", detail: "Sign in with an API key from the vault (Open WebUI → Settings → Account → API keys) instead of a password. Use a reference like op://\(secrets.vault)/Open WebUI/credential.") {
                    HStack {
                        TextField("op://\(secrets.vault)/…", text: $secrets.openWebUIKeyRef)
                            .textFieldStyle(.roundedBorder).frame(width: 220)
                        Button("Test") { Task { await test() } }
                            .buttonStyle(SettingButtonStyle()).disabled(secrets.openWebUIKeyRef.isEmpty)
                    }
                }
                if let keyCheck {
                    Text(keyCheck).font(.callout).foregroundStyle(Palette.secondaryText)
                }
            }
            #if os(macOS)
            if case .connected = secrets.status, !secrets.items.isEmpty {
                SettingsGroup("Items in \(secrets.vault)") {
                    ForEach(secrets.items) { item in
                        DisclosureGroup(isExpanded: Binding(get: { expanded == item.id }, set: { open in
                            expanded = open ? item.id : nil
                            if open, item.fields == nil { Task { await secrets.loadFields(item) } }
                        })) {
                            if let fields = item.fields {
                                ForEach(fields, id: \.reference) { field in
                                    HStack {
                                        Text(field.label).foregroundStyle(Palette.text)
                                        Spacer()
                                        Text(field.reference).font(.caption.monospaced()).foregroundStyle(Palette.secondaryText)
                                            .lineLimit(1).truncationMode(.middle)
                                        Button(copiedRef == field.reference ? "Copied" : "Copy Reference") {
                                            NSPasteboard.general.clearContents()
                                            NSPasteboard.general.setString(field.reference, forType: .string)
                                            copiedRef = field.reference
                                        }
                                        .buttonStyle(SettingButtonStyle())
                                    }
                                }
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        } label: {
                            HStack {
                                Text(item.title).foregroundStyle(Palette.text)
                                Text(item.category.replacingOccurrences(of: "_", with: " ").capitalized)
                                    .font(.caption).foregroundStyle(Palette.secondaryText)
                            }
                        }
                    }
                }
            }
            #endif
        }
        .task { if case .notSetUp = secrets.status { await secrets.refresh() } }
    }

    private var statusDetail: String {
        switch secrets.status {
        case .notSetUp: "Not connected."
        case .checking: "Checking…"
        case .connected(let summary): "Connected: \(summary)."
        case .failed(let message): message
        }
    }

    /// Looks the key up and checks it with the server, without showing it.
    private func test() async {
        keyCheck = "Checking…"
        do {
            let key = try await secrets.resolve(secrets.openWebUIKeyRef)
            guard let url = app.serverURL else { keyCheck = "Found the key. Add a server address to check it."; return }
            let user = try await APIClient(baseURL: url, token: key).sessionUser()
            keyCheck = "Works: signs in as \(user.name)."
        } catch {
            let failure = error as? APIError
            keyCheck = AppModel.apiKeyRefusal(status: failure?.status, message: failure?.message) ?? error.localizedDescription
        }
    }
}

private struct ArchivedChatsView: View {
    @Environment(AppModel.self) private var app
    @State private var chats: [ChatSummary] = []
    @State private var error: String?
    @State private var deleting: ChatSummary?

    var body: some View {
        SettingsPage {
            if let error {
                SettingsNotice(text: error) { self.error = nil }
            }
            SettingsGroup("Archived chats") {
                if chats.count > 1 {
                    SettingRow("Restore all", detail: "Move every archived chat back to Recents.") {
                        Button("Restore All") { Task { await restoreAll() } }
                            .buttonStyle(SettingButtonStyle())
                    }
                }
                if chats.isEmpty, error == nil {
                    SettingRow("No archived chats", detail: "Chats you archive appear here.") { EmptyView() }
                }
                ForEach(chats) { chat in
                    SettingRow(chat.title) {
                        HStack(spacing: 6) {
                            Button("Restore") { Task { await app.archive(chat.id, archived: true); await load() } }
                            Button("Delete…", role: .destructive) { deleting = chat }
                        }
                        .buttonStyle(SettingButtonStyle())
                    }
                }
            }
        }
        .navigationTitle("Archived Chats")
        .task { await load() }
        .alert("Delete chat?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { chat in
            Button("Delete", role: .destructive) { Task { await app.delete(chat.id); await load() } }
            Button("Cancel", role: .cancel) {}
        } message: { chat in
            Text("This deletes \u{201C}\(chat.title)\u{201D} and its threads. It can't be undone.")
        }
    }

    private func load() async {
        // A failed load says so, rather than showing "No archived chats" as if they were gone.
        do {
            chats = try await app.api?.archivedChats() ?? []
            error = nil
        } catch {
            if !ErrorText.isCancellation(error.localizedDescription) { self.error = error.localizedDescription }
        }
    }

    private func restoreAll() async {
        do {
            try await app.api?.unarchiveAllChats()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        await load()
        await app.reloadChats()
    }
}

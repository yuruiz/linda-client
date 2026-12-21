#if os(macOS)
import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Screenshot-and-ask from anywhere. Clicking the menu bar icon (or ⌃⌥Space) opens a floating ask bar
/// and dims the screen; dragging over part of the screen attaches that part to the bar as an image.
/// Sending starts a new chat (or continues a recent one) in the main window.
@MainActor
final class QuickAsk {
    static let shared = QuickAsk()
    static let shortcut = "⌃⌥Space"
    /// Settings › Quick Ask: the model it asks ("" for the default model for new chats) and the folder its
    /// chats go in ("" for none).
    static let modelKey = "quickAsk.model"
    static let folderKey = "quickAsk.folder"

    /// The model a question asks: Quick Ask's own when the server still lists it, else the default.
    static func model(in app: AppModel) -> String {
        let own = UserDefaults.standard.string(forKey: modelKey) ?? ""
        return !own.isEmpty && app.models.contains { $0.id == own } ? own : app.selectedModelId
    }

    fileprivate weak var app: AppModel?
    /// Brings up the main window when none is open (set by the main window's scene).
    var openMainWindow: (() -> Void)?
    private var hotKey: EventHotKeyRef?
    private var bar: NSPanel?
    private var overlays: [ShotOverlay] = []
    fileprivate let state = QuickAskState()

    private var statusItem: NSStatusItem?
    private var menu: NSMenu?

    /// The menu bar item, built in AppKit: SwiftUI's MenuBarExtra sent this app into an endless re-render.
    /// Click opens the ask bar; right-click (or ⌃-click) shows the menu.
    func setMenuBarItem(_ shown: Bool) {
        if !shown { if let statusItem { NSStatusBar.system.removeStatusItem(statusItem) }; statusItem = nil; return }
        guard statusItem == nil else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = MenuBarIcon.icon
        item.button?.toolTip = "Ask Linda (right-click for more)"
        item.button?.target = StatusClick.shared
        item.button?.action = #selector(StatusClick.clicked)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        let menu = NSMenu()
        menu.addItem(MenuAction("Ask About the Screen…  \(Self.shortcut)") { QuickAsk.shared.open() }.item)
        menu.addItem(.separator())
        menu.addItem(MenuAction("New Chat") { NSApp.activate(); QuickAsk.shared.app?.newChat(); QuickAsk.shared.showMain() }.item)
        menu.addItem(MenuAction("Open Linda") { NSApp.activate(); QuickAsk.shared.showMain() }.item)
        self.menu = menu
        statusItem = item
    }

    fileprivate func statusClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            guard let statusItem, let menu else { return }
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
        } else {
            bar == nil ? open() : close()
        }
    }

    func showMain() {
        if let window = NSApp.windows.first(where: { $0.canBecomeMain }) { window.makeKeyAndOrderFront(nil) } else { openMainWindow?() }
    }

    func install(_ app: AppModel) {
        self.app = app
        setMenuBarItem(UserDefaults.standard.object(forKey: "menubar.enabled") as? Bool ?? true)
        guard hotKey == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
            Task { @MainActor in QuickAsk.shared.bar == nil ? QuickAsk.shared.open() : QuickAsk.shared.close() }
            return noErr
        }, 1, &spec, nil, nil)
        let id = EventHotKeyID(signature: OSType(0x434C4441), id: 1)  // "CLDA"
        RegisterEventHotKey(UInt32(kVK_Space), UInt32(controlKey | optionKey), id, GetApplicationEventTarget(), 0, &hotKey)
    }

    // MARK: The ask bar

    /// Opens the ask bar and dims the screens for a drag.
    func open() {
        guard let app else { return }
        if bar != nil { bar?.makeKeyAndOrderFront(nil); return }
        state.reset(model: Self.model(in: app))
        let panel = KeyPanel(contentRect: NSRect(x: 0, y: 0, width: 760, height: 120),
                             styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
                             backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let root = AskBar(state: state, close: { [weak self] in self?.close() },
                          retake: { [weak self] in self?.showOverlays() },
                          send: { [weak self] in self?.send() })
            .environment(app)
            .environment(app.look)
            .tint(app.look.accent)
            .preferredColorScheme(app.effectiveColorScheme)
        let hosting = NSHostingView(rootView: root)
        hosting.sizingOptions = [.intrinsicContentSize]
        panel.contentView = hosting
        let size = hosting.fittingSize
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.minY + frame.height * 0.2,
                                  width: size.width, height: size.height), display: true)
        }
        bar = panel
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        showOverlays()
    }

    func close() {
        hideOverlays()
        bar?.orderOut(nil)
        bar = nil
        if let image = state.image { try? FileManager.default.removeItem(at: image) }
        state.image = nil
    }

    // MARK: Dragging out a screenshot

    private func showOverlays() {
        guard overlays.isEmpty else { return }
        // Screen Recording is needed to see other apps; macOS asks once, then it's in System Settings.
        if !CGPreflightScreenCaptureAccess() {
            state.needsPermission = !CGRequestScreenCaptureAccess()
            if state.needsPermission { return }
        }
        state.needsPermission = false
        overlays = NSScreen.screens.map { screen in
            let overlay = ShotOverlay(screen: screen) { [weak self] rect in self?.captured(rect) }
            overlay.orderFrontRegardless()
            return overlay
        }
        bar?.makeKeyAndOrderFront(nil)
    }

    private func hideOverlays() {
        overlays.forEach { $0.orderOut(nil) }
        overlays = []
    }

    /// Takes the dragged rect (global, bottom-left origin) once the dimming is gone.
    private func captured(_ rect: NSRect?) {
        hideOverlays()
        guard let rect else { close(); return }
        let primary = NSScreen.screens.first?.frame.height ?? 0
        let r = "\(Int(rect.minX)),\(Int(primary - rect.maxY)),\(Int(rect.width)),\(Int(rect.height))"
        let url = FileManager.default.temporaryDirectory.appending(path: "Screenshot \(Self.stamp()).png")
        Task.detached {
            try? await Task.sleep(for: .milliseconds(120))   // let the overlay leave the screen
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-x", "-R", r, url.path]
            try? process.run()
            process.waitUntilExit()
            await MainActor.run {
                guard FileManager.default.fileExists(atPath: url.path) else { return }
                // The bar was closed while the capture ran: nothing will use or remove the file.
                guard self.bar != nil else { try? FileManager.default.removeItem(at: url); return }
                if let old = self.state.image { try? FileManager.default.removeItem(at: old) }
                self.state.image = url
                self.bar?.makeKeyAndOrderFront(nil)
                NSApp.activate()
            }
        }
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'at' h.mm.ss a"
        return f.string(from: .now)
    }

    // MARK: Sending

    private func send() {
        // Skills picked with $ or / go ahead of the question as <$id|Name> tokens.
        let question = SkillMentions.outgoing(state.text, mentions: state.mentions).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, let app, let api = app.api else { return }
        let image = state.image
        let model = state.model.isEmpty ? app.selectedModelId : state.model
        state.image = nil   // the send owns it now
        close()
        NSApp.activate()
        // Always a new chat, in Settings › Quick Ask's folder when it still exists.
        app.newChat()
        let chat: ChatController = app.draft
        let folder = UserDefaults.standard.string(forKey: Self.folderKey) ?? ""
        if !folder.isEmpty, app.folders.contains(where: { $0.id == folder }) { chat.newChatFolderId = folder }
        // The new chat asks Quick Ask's model.
        chat.composer.model = model
        showMain()
        Task {
            var attachments: [Attachment] = []
            if let image {
                var attachment = Attachment(kind: .file, name: image.lastPathComponent, status: .uploading)
                do {
                    let file = try await api.upload(image)
                    attachment.serverId = file.id
                    attachment.size = file.size
                    attachment.contentType = "image/png"
                    attachment.status = .ready
                    attachments.append(attachment)
                } catch {
                    try? FileManager.default.removeItem(at: image)
                    // Keep the question: the new chat's composer takes it.
                    app.pendingComposerText = question
                    app.lastError = "Couldn't attach the screenshot: \(error.localizedDescription)"
                    return
                }
                try? FileManager.default.removeItem(at: image)
            }
            await chat.send(question, attachments: attachments, model: model, codeInterpreter: chat.codeInterpreter)
        }
    }
}

/// What the ask bar holds while it's open.
@MainActor @Observable
fileprivate final class QuickAskState {
    var text = ""
    /// Skills picked with `$` or `/`, as chips above the text.
    var mentions: [SkillMention] = []
    var image: URL?
    var model = ""
    var needsPermission = false

    func reset(model: String) {
        text = ""; mentions = []; image = nil; needsPermission = false
        self.model = model
    }
}

/// Routes the status item's clicks.
@MainActor
private final class StatusClick: NSObject {
    static let shared = StatusClick()
    @objc func clicked() { QuickAsk.shared.statusClicked() }
}

/// Dims one screen; a drag over it picks the part to capture. Esc or a click without a drag cancels.
private final class ShotOverlay: NSWindow {
    init(screen: NSScreen, done: @escaping (NSRect?) -> Void) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        isReleasedWhenClosed = false
        contentView = ShotView(done: done)
    }
    override var canBecomeKey: Bool { false }
}

private final class ShotView: NSView {
    let done: (NSRect?) -> Void
    private var start: NSPoint?
    private var current: NSPoint?
    private var mouse: NSPoint?

    init(done: @escaping (NSRect?) -> Void) {
        self.done = done
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func updateTrackingAreas() {
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }
    override func cursorUpdate(with event: NSEvent) { NSCursor.crosshair.set() }
    override func mouseMoved(with event: NSEvent) { mouse = convert(event.locationInWindow, from: nil); NSCursor.crosshair.set(); needsDisplay = true }
    override func mouseExited(with event: NSEvent) { mouse = nil; needsDisplay = true }
    override func mouseDown(with event: NSEvent) { start = convert(event.locationInWindow, from: nil); current = start; needsDisplay = true }
    override func mouseDragged(with event: NSEvent) { current = convert(event.locationInWindow, from: nil); mouse = current; needsDisplay = true }
    override func mouseUp(with event: NSEvent) {
        defer { start = nil; current = nil; needsDisplay = true }
        guard let rect = selection, rect.width > 4, rect.height > 4, let window else { done(nil); return }
        done(window.convertToScreen(rect))
    }

    private var selection: NSRect? {
        guard let start, let current else { return nil }
        return NSRect(x: min(start.x, current.x), y: min(start.y, current.y), width: abs(start.x - current.x), height: abs(start.y - current.y))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.22).setFill()
        bounds.fill()
        if let rect = selection {
            NSColor.clear.setFill()
            rect.fill(using: .copy)
            NSColor.white.withAlphaComponent(0.9).setStroke()
            let border = NSBezierPath(rect: rect.insetBy(dx: 0.5, dy: 0.5))
            border.lineWidth = 1
            border.stroke()
        } else if let mouse {
            // The hint that follows the pointer.
            let text = NSAttributedString(string: "Drag to take a screenshot", attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.white,
            ])
            let size = text.size()
            let box = NSRect(x: mouse.x + 14, y: mouse.y - size.height - 18, width: size.width + 12, height: size.height + 6)
            NSColor.black.withAlphaComponent(0.75).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            text.draw(at: NSPoint(x: box.minX + 6, y: box.minY + 3))
        }
    }
}

/// A menu item that runs a closure (it keeps itself alive as the item's represented object).
private final class MenuAction: NSObject {
    let item: NSMenuItem
    private let run: () -> Void
    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        super.init()
        item.target = self
        item.action = #selector(fire)
        item.representedObject = self
    }
    @objc private func fire() { run() }
}

@MainActor
enum MenuBarIcon {
    /// The app's custom SF Symbol (linda.carabiner) trimmed to its ink and drawn 16 pt tall, the height of the system's own menu bar icons.
    static let icon: NSImage = {
        let source = NSImage(symbolName: "linda.carabiner", bundle: .main, variableValue: 1) ?? NSImage()
        // Find the glyph's bounds inside the symbol's margins.
        let side = 256
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)
        var ink = NSRect(x: 0, y: 0, width: 1, height: 1)
        if let rep {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
            source.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
            NSGraphicsContext.restoreGraphicsState()
            var minX = side, minY = side, maxX = 0, maxY = 0
            for y in 0..<side { for x in 0..<side where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            } }
            if maxX > minX, maxY > minY {
                // Bitmap rows run top-down; drawing rects run bottom-up.
                ink = NSRect(x: CGFloat(minX) / CGFloat(side), y: CGFloat(side - 1 - maxY) / CGFloat(side),
                             width: CGFloat(maxX - minX + 1) / CGFloat(side), height: CGFloat(maxY - minY + 1) / CGFloat(side))
            }
        }
        let height: CGFloat = 16
        let width = (height * ink.width * source.size.width / (ink.height * source.size.height)).rounded()
        // A fixed bitmap at 2x: a drawing-handler image made the menu bar item redraw (and the app re-render) without end.
        let scale: CGFloat = 2
        let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * scale), pixelsHigh: Int(height * scale),
                                   bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        let sized = NSImage(size: NSSize(width: width, height: height))
        if let out {
            out.size = NSSize(width: width, height: height)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
            let size = source.size
            source.draw(in: NSRect(x: 0, y: 0, width: width, height: height),
                        from: NSRect(x: ink.minX * size.width, y: ink.minY * size.height,
                                     width: ink.width * size.width, height: ink.height * size.height),
                        operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            sized.addRepresentation(out)
        }
        sized.isTemplate = true
        sized.accessibilityDescription = "Linda"
        return sized
    }()
}

/// A borderless panel that can take typing.
private final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// The floating ask bar: logo, the captured image, the question, where it goes, and send.
private struct AskBar: View {
    @Environment(AppModel.self) private var app
    @Environment(Look.self) private var look
    @Bindable var state: QuickAskState
    let close: () -> Void
    let retake: () -> Void
    let send: () -> Void
    @FocusState private var focused: Bool
    @State private var hoverImage = false
    @State private var recorder = AudioRecorder()
    @State private var transcribing = false
    @State private var slashMenu = SlashCommandMenu()

    private var canSend: Bool { !state.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !state.mentions.isEmpty }
    private var chosen: AIModel? { app.models.first { $0.id == state.model } }

    var body: some View {
        VStack(spacing: 6) {
            // Slash commands list above the box, inside the panel (a list outside its bounds would be cut off).
            if slashMenu.listing(state.text, app: app) != .hidden {
                SlashCommandList(menu: slashMenu, text: $state.text, mentions: $state.mentions)
                    .frame(width: 760)
            }
            // The same box as the chat bar: glass, a 15 pt corner, a 1 pt edge and its 30 pt buttons.
            VStack(alignment: .leading, spacing: 10) {
                if !state.mentions.isEmpty { SkillMentionChips(mentions: $state.mentions) }
                HStack(alignment: .bottom) {
                    Button(action: retake) {
                        Image(systemName: "plus").iconStyle()
                    }
                    .buttonStyle(ChatBarButtonStyle())
                    .tip("Take a screenshot")
                    .accessibilityLabel("Take a screenshot")
                    imageChip
                    TextField("What can I help you with today?", text: $state.text, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(.system(size: look.bodySize))
                        .lineLimit(6)
                        .padding(.horizontal, 7)
                        .frame(maxWidth: .infinity, minHeight: ChatBarButtonStyle.size, alignment: .leading)
                        .focused($focused)
                        .slashCommandKeys(slashMenu, text: $state.text, mentions: $state.mentions)
                        .onKeyPress(.return, phases: .down) { press in
                            if press.modifiers.contains(.shift) { return .ignored }
                            if !slashMenu.matches(state.text, app: app).isEmpty { return .ignored }
                            if canSend { send() }
                            return .handled
                        }
                    micButton
                    if !state.text.isEmpty || !state.mentions.isEmpty {
                        Button(action: send) {
                            Image(systemName: "arrow.turn.down.left").iconStyle()
                        }
                        .buttonStyle(ChatBarButtonStyle())
                        .disabled(!canSend)
                        .tip("Send", shortcut: "↩")
                        .accessibilityLabel("Send")
                    }
                }
            }
            .padding(8)
            .frame(width: 760)
            .glassPanel(cornerRadius: 15)
            .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(Palette.chatBarBorder, lineWidth: 1) }
            .shadow(color: .black.opacity(0.18), radius: 18, y: 8)
            .slashCommandMenu(slashMenu, text: $state.text, mentions: $state.mentions,
                              focus: Binding(get: { focused }, set: { focused = $0 }), showsList: false)
            if let note {
                Text(note)
                    .font(look.captionFont)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(.black.opacity(0.7), in: Capsule())
            }
        }
        .padding(28)   // room for the shadow
        .onExitCommand(perform: close)
        .onAppear { focused = true }
        .onDisappear { if recorder.isRecording, let url = recorder.stop() { try? FileManager.default.removeItem(at: url) } }
    }

    private var note: String? {
        if state.needsPermission {
            return "To attach screenshots, allow Linda in System Settings › Privacy & Security › Screen & System Audio Recording."
        }
        if state.image != nil, let chosen, chosen.visionExplicit, !chosen.vision {
            return "\(chosen.name) can't see images (Vision is off for it in Open WebUI)."
        }
        return nil
    }

    @ViewBuilder private var imageChip: some View {
        if let url = state.image, let picture = NSImage(contentsOf: url) {
            HStack(spacing: 6) {
                Image(nsImage: picture).resizable().scaledToFill()
                    .frame(width: 22, height: 22)
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                Text("Image").font(.system(size: 13))
                Button {
                    try? FileManager.default.removeItem(at: url)
                    state.image = nil
                    retake()
                } label: {
                    Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                }
                .buttonStyle(HoverButtonStyle())
                .foregroundStyle(Palette.secondaryText)
                .opacity(hoverImage ? 1 : 0.5)
                .tip("Remove and drag again")
                .accessibilityLabel("Remove screenshot")
            }
            .padding(.leading, 4).padding(.trailing, 8).padding(.vertical, 4)
            .background(Palette.text.opacity(0.06), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .frame(height: ChatBarButtonStyle.size)
            .onHover { hoverImage = $0 }
        }
    }

    /// Dictation, as in the chat bar: speech to text through Open WebUI, added to the question.
    private var micButton: some View {
        Button {
            Task { await toggleDictation() }
        } label: {
            if transcribing {
                ProgressView().controlSize(.small)
            } else if recorder.isRecording {
                Image(systemName: "stop.circle.fill").iconStyle()
                    .foregroundStyle(.red)
                    .symbolEffect(.pulse)
            } else {
                Image(systemName: "microphone").iconStyle()
            }
        }
        .buttonStyle(ChatBarButtonStyle())
        .tip(recorder.isRecording ? "Stop dictation" : "Dictate")
        .accessibilityLabel(recorder.isRecording ? "Stop dictation" : "Dictate")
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
            } catch {
                app.lastError = error.localizedDescription
            }
            try? FileManager.default.removeItem(at: url)
        } else {
            do { try await recorder.start() } catch { app.lastError = error.localizedDescription }
        }
    }
}
#endif

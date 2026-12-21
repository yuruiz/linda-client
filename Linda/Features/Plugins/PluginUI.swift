import SwiftUI
import WebKit

// What Open WebUI's tools and functions show in a chat beyond text: toasts, Rich UI embeds, files they
// attach, suggested follow-ups, Action buttons under a reply, the JavaScript `execute` asks the client to
// run, and the settings (valves) each person can change.

// MARK: - Toasts

/// A plugin's `notification` event: a short toast (info, success, warning or error).
struct PluginNotice: Identifiable, Hashable {
    let id = UUID()
    var kind: String
    var text: String

    var icon: String {
        switch kind {
        case "success": "checkmark.circle"
        case "warning": "exclamationmark.triangle"
        case "error": "xmark.octagon"
        default: "info.circle"
        }
    }

    var tint: Color {
        switch kind {
        case "success": .green
        case "warning": .orange
        case "error": .red
        default: Palette.secondaryText
        }
    }
}

/// Toasts stacked at the top of the window; a click dismisses one.
struct NoticeStack: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        VStack(spacing: 8) {
            ForEach(app.notices) { notice in
                NoticeToast(notice: notice) { app.dismiss(notice) }
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .padding(.top, 12)
        .frame(maxWidth: 420)
        .animation(.easeOut(duration: 0.2), value: app.notices)
    }
}

private struct NoticeToast: View {
    @Environment(Look.self) private var look
    let notice: PluginNotice
    let dismiss: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: dismiss) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: notice.icon).foregroundStyle(notice.tint)
                Text(notice.text).font(look.uiFont).foregroundStyle(Palette.text)
                    .multilineTextAlignment(.leading).lineLimit(4)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(Palette.canvas, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous).fill(hovering ? Palette.hover : .clear)
            }
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.hairline))
            .shadow(color: .black.opacity(0.1), radius: 10, y: 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .tip("Dismiss")
    }
}

// MARK: - execute

/// Runs the JavaScript a plugin sends with `__event_call__({"type": "execute"})`, as Open WebUI's web
/// app does (the code is the body of an async function; what it returns goes back to the plugin).
@MainActor
final class ScriptRunner: NSObject, WKNavigationDelegate {
    static let shared = ScriptRunner()
    private static let blankPage = "<!DOCTYPE html><html><body></body></html>"
    private lazy var webView: WKWebView = {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
        view.navigationDelegate = self
        view.loadHTMLString(Self.blankPage, baseURL: nil)
        return view
    }()

    /// Always answers, at the latest after `timeout`: plugin code written for the web app may wait on page
    /// content that doesn't exist here, and the server waits for the reply with no time limit.
    func run(_ code: String, timeout: Duration = .seconds(60)) async -> JSONValue {
        let once = Once()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            let timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled, once.continuation != nil else { return }
                once.finish(["error": .string("Timed out: the script didn't finish in time.")])
                // Drop whatever the script left pending.
                self.webView.loadHTMLString(Self.blankPage, baseURL: nil)
            }
            Task { @MainActor in
                let value = await self.evaluate(code)
                timer.cancel()
                once.finish(value)
            }
        }
    }

    private func evaluate(_ code: String) async -> JSONValue {
        do {
            // Passed back as JSON text, so values arrive as the plugin would get them from a browser.
            let wrapped = "const __value = await (async () => {\n\(code)\n})(); return JSON.stringify(__value === undefined ? null : __value);"
            let result = try await webView.callAsyncJavaScript(wrapped, arguments: [:], in: nil, contentWorld: .page)
            guard let text = result as? String,
                  let value = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return JSONValue.from(result) }
            return value
        } catch {
            return ["error": .string(error.localizedDescription)]
        }
    }

    /// The runner stays on its blank page: scripts can't navigate it somewhere else for later calls.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .allow }
        return url.scheme == "about" ? .allow : .cancel
    }

    @MainActor private final class Once {
        var continuation: CheckedContinuation<JSONValue, Never>?
        func finish(_ value: JSONValue) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }
}

// MARK: - Rich UI embeds

/// One Rich UI embed from a tool, an action or an `embeds` event: an HTML document or a web address,
/// shown at its own height. It talks to the chat the way Open WebUI's embeds do, with `postMessage`:
/// `iframe:height` sizes it, `input:prompt` fills the composer, `input:prompt:submit` and `action:submit`
/// send (after the person confirms).
struct EmbedView: View {
    let embed: JSONValue
    /// The tool call's arguments, as `window.args` (a JSON string) for the embed's script.
    var args: String? = nil
    var onMessage: (EmbedMessage) -> Void = { _ in }
    @State private var height: CGFloat = 80

    enum EmbedMessage { case prompt(String), submitPrompt(String), submit }

    static func source(_ embed: JSONValue) -> EmbedWebView.Source? {
        guard let text = embed.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.hasPrefix("http://") || text.hasPrefix("https://") { return URL(string: text).map { .url($0) } }
        if text.hasPrefix("//") { return URL(string: "https:" + text).map { .url($0) } }
        return .html(text)
    }

    var body: some View {
        if let source = Self.source(embed) {
            EmbedWebView(source: source, args: args, height: $height, onMessage: onMessage)
                .frame(height: min(max(height, 40), 2400))
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Palette.hairline))
                .fullScreenArtifact(Self.title(source)) { FullScreenEmbed(source: source, args: args, onMessage: onMessage) }
        }
    }

    static func title(_ source: EmbedWebView.Source) -> String {
        if case .url(let url) = source, let host = url.host() { return host }
        return "Rich UI"
    }
}

/// An embed in the full-screen sheet: its own web view, filling the sheet and scrolling. Sending from
/// it closes the sheet first, so the chat can ask the person to confirm.
private struct FullScreenEmbed: View {
    @Environment(\.dismiss) private var dismiss
    let source: EmbedWebView.Source
    let args: String?
    let onMessage: (EmbedView.EmbedMessage) -> Void
    @State private var height: CGFloat = 0

    var body: some View {
        EmbedWebView(source: source, args: args, height: $height, onMessage: { message in
            switch message {
            case .prompt:
                onMessage(message)
            case .submitPrompt, .submit:
                dismiss()
                Task {
                    try? await Task.sleep(for: .milliseconds(400))
                    onMessage(message)
                }
            }
        }, fill: true)
    }
}

struct EmbedWebView: PlatformViewRepresentable {
    enum Source: Equatable { case html(String), url(URL) }
    let source: Source
    let args: String?
    @Binding var height: CGFloat
    let onMessage: (EmbedView.EmbedMessage) -> Void
    /// Full screen: the page fills the view, scrolls and zooms instead of passing scrolls to the chat.
    var fill = false

    final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
        var parent: EmbedWebView
        var loaded: Source?
        init(_ parent: EmbedWebView) { self.parent = parent }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame else { return }   // not from frames the embed loads
            let data = JSONValue.from(message.body)
            switch data["type"]?.string {
            case "linda:size", "iframe:height":
                guard let value = data["height"]?.double, value > 0 else { return }
                let height = CGFloat(value)
                Task { @MainActor in if abs(self.parent.height - height) > 0.5 { self.parent.height = height } }
            case "input:prompt":
                if let text = data["text"]?.string { parent.onMessage(.prompt(text)) }
            case "input:prompt:submit":
                if let text = data["text"]?.string, !text.isEmpty { parent.onMessage(.submitPrompt(text)) }
            case "action:submit":
                parent.onMessage(.submit)
            case "pong":
                message.webView?.evaluateJavaScript("window.postMessage({type:'pong:ack'}, '*')")
            default:
                break
            }
        }

        /// Links open in the browser; the embed itself stays put.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard action.navigationType == .linkActivated || (action.targetFrame == nil),
                  let url = action.request.url, url.scheme?.hasPrefix("http") == true else { return .allow }
            await Self.openExternally(url)
            return .cancel
        }

        /// `window.open` and target=_blank links go to the browser too.
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url { Task { await Self.openExternally(url) } }
            return nil
        }

        @MainActor static func openExternally(_ url: URL) async {
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            await UIApplication.shared.open(url)
            #endif
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// Forwards the embed's `postMessage` calls (which reach its own window, as it has no parent here) and
    /// reports the document's height as it changes.
    private static let bridge = """
    (function () {
      const send = (m) => { try { webkit.messageHandlers.embed.postMessage(m); } catch (e) {} };
      window.addEventListener('message', (e) => { if (e.data && typeof e.data === 'object' && e.data.type) send(e.data); });
      const report = () => {
        // The body's own box, not scrollHeight (never less than the viewport), so the embed can shrink.
        const b = document.body;
        if (!b) return;
        const s = getComputedStyle(b);
        const h = Math.ceil(b.getBoundingClientRect().height + (parseFloat(s.marginTop) || 0) + (parseFloat(s.marginBottom) || 0));
        send({ type: 'linda:size', height: h });
      };
      const start = () => {
        report();
        try { const o = new ResizeObserver(report); o.observe(document.documentElement); if (document.body) o.observe(document.body); } catch (e) {}
        window.addEventListener('load', report);
        setTimeout(report, 300); setTimeout(report, 1200);
      };
      if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
    })();
    """

    private func make(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()   // no storage shared between embeds, chats or launches
        let content = config.userContentController
        content.add(context.coordinator, name: "embed")
        if let args, let literal = try? String(data: JSONEncoder().encode(args), encoding: .utf8) {
            content.addUserScript(WKUserScript(source: "window.args = \(literal);", injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        content.addUserScript(WKUserScript(source: Self.bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = fill ? WKWebView(frame: .zero, configuration: config) : SnippetWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.uiDelegate = context.coordinator
        #if os(macOS)
        view.setValue(false, forKey: "drawsBackground")
        view.allowsMagnification = fill
        #else
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = fill
        view.scrollView.backgroundColor = .clear
        #endif
        return view
    }

    private func update(_ view: WKWebView, _ context: Context) {
        context.coordinator.parent = self
        guard context.coordinator.loaded != source else { return }
        context.coordinator.loaded = source
        switch source {
        case .html(let html):
            // A blank origin of its own, like Open WebUI's sandboxed srcdoc frame.
            view.loadHTMLString(html, baseURL: URL(string: "https://embed.linda.invalid/"))
        case .url(let url):
            view.load(URLRequest(url: url))
        }
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { make(context) }
    func updateNSView(_ view: WKWebView, context: Context) { update(view, context) }
    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }
    #else
    func makeUIView(context: Context) -> WKWebView { make(context) }
    func updateUIView(_ view: WKWebView, context: Context) { update(view, context) }
    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeAllScriptMessageHandlers()
    }
    #endif
}

// MARK: - Files a reply carries

/// Images and files a tool or plugin attached to a reply (`files` events and tool results).
struct ReplyFilesView: View {
    @Environment(AppModel.self) private var app
    @Environment(Look.self) private var look
    let files: [JSONValue]

    var body: some View {
        let images = files.filter(Self.isImage)
        let others = files.filter { !Self.isImage($0) && Self.fileId($0) != nil }
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(images.enumerated()), id: \.offset) { _, file in
                if let url = Self.url(file, server: app.serverURL) {
                    AuthorizedImage(url: url)
                }
            }
            if !others.isEmpty {
                FlowLayout(spacing: 6) {
                    ForEach(Array(others.enumerated()), id: \.offset) { _, file in
                        let name = file["name"]?.string ?? "File"
                        Button {
                            if let id = Self.fileId(file) {
                                app.openSource = SourceSelection(citation: .file(id: id, name: name), passages: [])
                            }
                        } label: {
                            Label(name, systemImage: "doc").font(look.captionFont).lineLimit(1)
                                .padding(.horizontal, 9).padding(.vertical, 4)
                        }
                        .buttonStyle(PillButtonStyle(compact: true))
                        .tip("Open \(name)")
                    }
                }
            }
        }
    }

    static func isImage(_ file: JSONValue) -> Bool {
        file["type"]?.string == "image" || (file["content_type"]?.string ?? file["meta"]?["content_type"]?.string ?? "").hasPrefix("image/")
    }

    static func url(_ file: JSONValue, server: URL?) -> URL? {
        if let text = file["url"]?.string, !text.isEmpty {
            if text.hasPrefix("data:") || text.hasPrefix("http") { return URL(string: text) }
            if let server { return URL(string: text, relativeTo: server)?.absoluteURL }
        }
        guard let id = fileId(file), let server else { return nil }
        return server.appending(path: "/api/v1/files/\(id)/content")
    }

    /// An uploaded file's id, from the file or from a `/api/v1/files/{id}/content` address.
    static func fileId(_ file: JSONValue) -> String? {
        if let id = file["id"]?.string ?? file["file"]?["id"]?.string, !id.isEmpty { return id }
        guard let url = file["url"]?.string, let range = url.range(of: "/files/") else { return nil }
        return url[range.upperBound...].split(separator: "/").first.map(String.init)
    }
}

/// An image from the server (sent with the session) or the web, fitted to the reply's width.
struct AuthorizedImage: View {
    @Environment(AppModel.self) private var app
    let url: URL
    @State private var image: PlatformImage?
    /// The file as loaded, for the full-screen view (which zooms and plays animation).
    @State private var data: Data?
    @State private var failed = false

    var body: some View {
        Group {
            if let image {
                Group {
                    #if os(macOS)
                    Image(nsImage: image).resizable().scaledToFit()
                    #else
                    Image(uiImage: image).resizable().scaledToFit()
                    #endif
                }
                .fullScreenArtifact("Image", isAvailable: data != nil) {
                    if let data { ImageFileView(data: data, isSVG: false) }
                }
            } else if failed {
                Label("Couldn't load the image", systemImage: "photo").foregroundStyle(Palette.secondaryText)
            } else {
                ProgressView().controlSize(.small).frame(height: 60)
            }
        }
        .frame(maxWidth: 520, maxHeight: 520, alignment: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: url) { await load() }
    }

    private func load() async {
        let fetched: Data?
        if let api = app.api {
            fetched = try? await api.markdownImage(url.absoluteString)
        } else {
            fetched = (try? await URLSession.shared.data(for: URLRequest(url: url)))?.0
        }
        guard let data = fetched, let picture = ImageFileView.still(data) else {
            failed = true
            return
        }
        self.data = data
        image = picture
    }

    /// The session token only goes to the server itself: same scheme, host and port (default ports filled in).
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool { APIClient.sameOrigin(a, b) }
}

// MARK: - Follow-ups

/// Suggested next questions under the latest reply; a click sends one.
struct FollowUpsView: View {
    @Environment(Look.self) private var look
    let followUps: [String]
    let send: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Follow up").font(look.captionFont).foregroundStyle(Palette.secondaryText).padding(.bottom, 4)
            ForEach(followUps, id: \.self) { question in
                FollowUpRow(text: question) { send(question) }
            }
        }
    }
}

private struct FollowUpRow: View {
    @Environment(Look.self) private var look
    let text: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.turn.down.right").font(.system(size: 11)).foregroundStyle(Palette.secondaryText)
                Text(text).font(look.uiFont).foregroundStyle(hovering ? Palette.text : Palette.secondaryText)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(hovering ? Palette.hover : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .tip("Ask this")
    }
}

// MARK: - Actions

/// An Action function's button in the row under a reply: its icon, or a sparkle.
struct ActionButton: View {
    let action: ModelAction
    let running: Bool
    let run: () -> Void

    var body: some View {
        Button(action: run) {
            if running {
                ProgressView().controlSize(.mini)
            } else if action.icon != nil {
                RemoteIcon(url: action.icon, fallback: "sparkles")
                    .frame(width: 15, height: 15)
                    .modifier(TemplateIfSVG(url: action.icon))
            } else {
                Image(systemName: "sparkles")
            }
        }
        .disabled(running)
        .tip(action.description.isEmpty ? action.name : "\(action.name): \(action.description)")
        .accessibilityLabel(action.name)
    }
}

/// Monochrome SVG icons are drawn black; in dark mode they're lightened, as Open WebUI inverts them.
private struct TemplateIfSVG: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    let url: URL?
    func body(content: Content) -> some View {
        if scheme == .dark, url?.absoluteString.hasPrefix("data:image/svg") == true {
            content.colorInvert().opacity(0.8)
        } else {
            content
        }
    }
}

// MARK: - Valves

/// Whose settings a valves sheet edits: a tool's or a function's, the admin's or the person's own.
struct ValvesTarget: Identifiable, Hashable {
    var collection: String
    var id: String
    var name: String
    /// The person's own settings (UserValves) rather than the plugin's (Valves, admins only).
    var user = true
    var identity: String { "\(collection)/\(id)/\(user)" }
}

/// A plugin's settings as a form built from the schema the server reports, as Open WebUI's valves form
/// does: each setting is Default (the plugin's own value) or Custom, with switches, choices, passwords,
/// sliders, colors, lists and text as the schema asks.
struct ValvesSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    let target: ValvesTarget

    @State private var fields: [ValveField] = []
    @State private var values: [String: JSONValue] = [:]
    @State private var loaded = false
    @State private var saving = false
    @State private var error: String?
    /// The current values couldn't be read; saving would overwrite them, so Save stays off.
    @State private var loadFailed = false

    var body: some View {
        SheetContainer(target.user ? "Your Settings" : "Settings", subtitle: target.name, width: .form, height: fields.isEmpty ? nil : 520,
                       primary: SheetAction(title: "Save", isEnabled: !fields.isEmpty && !loadFailed, isBusy: saving) {
                           Task { await save() }
                       },
                       error: error, id: "valves") {
            if !loaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if fields.isEmpty && !loadFailed {
                SheetNote(text: target.user ? "\(target.name) has no settings for you to change." : "\(target.name) has no settings.")
            } else {
                SheetSection {
                    ForEach(fields) { field in
                        ValveRow(field: field, value: Binding(get: { values[field.key] ?? .null }, set: { values[field.key] = $0 }))
                    }
                }
            }
        }
        .task { await load() }
    }

    private func load() async {
        guard let api = app.api else { return }
        do {
            let (spec, current) = try await api.valves(target.collection, id: target.id, user: target.user)
            fields = ValveField.fields(from: spec)
            var values: [String: JSONValue] = [:]
            for field in fields { values[field.key] = current?[field.key] ?? .null }
            self.values = values
        } catch {
            loadFailed = true
            self.error = error.localizedDescription
        }
        loaded = true
    }

    private func save() async {
        guard let api = app.api else { return }
        if let bad = fields.first(where: { !$0.accepts(values[$0.key] ?? .null) }) {
            error = "\(bad.title) must be a number."
            return
        }
        saving = true
        defer { saving = false }
        var body: [String: JSONValue] = [:]
        for field in fields { body[field.key] = field.outgoing(values[field.key] ?? .null) }
        do {
            _ = try await api.updateValves(target.collection, id: target.id, user: target.user, values: .object(body))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// One setting from a valves schema.
struct ValveField: Identifiable, Hashable {
    enum Control: Hashable {
        case toggle, choice([PendingQuestion.Option]), multiChoice([PendingQuestion.Option]), password
        case range(min: Double, max: Double, step: Double), color, number(integer: Bool), list, text, multiline
    }
    var key: String
    var title: String
    var detail: String
    var required: Bool
    var defaultValue: JSONValue
    var control: Control
    var nullable: Bool
    var id: String { key }

    static func fields(from spec: JSONValue?) -> [ValveField] {
        guard let spec, let properties = spec["properties"]?.object else { return [] }
        let required = Set((spec["required"]?.array ?? []).compactMap(\.string))
        // The schema keeps the class's order in its keys; JSON objects lose it, so the required ones come first.
        let keys = properties.keys.sorted { (required.contains($0) ? 0 : 1, $0) < (required.contains($1) ? 0 : 1, $1) }
        return keys.compactMap { key in
            guard let property = properties[key] else { return nil }
            let types = ([property["type"]?.string] + (property["anyOf"]?.array ?? []).map { $0["type"]?.string }).compactMap { $0 }
            let type = types.first { $0 != "null" } ?? "string"
            let input = property["input"]
            func options(_ value: JSONValue?) -> [PendingQuestion.Option] {
                (value?.array ?? []).compactMap { option in
                    if let text = option.string { return .init(label: text, value: text) }
                    if let number = option.double { let text = number.formatted(); return .init(label: text, value: text) }
                    guard let value = option["value"]?.string else { return nil }
                    return .init(label: option["label"]?.string ?? value, value: value)
                }
            }
            let control: Control
            if let choices = property["enum"]?.array, !choices.isEmpty {
                control = .choice(options(.array(choices)))
            } else if type == "boolean" {
                control = .toggle
            } else if input?["type"]?.string == "multiselect", input?["options"] != nil {
                control = .multiChoice(options(input?["options"]))
            } else if input?["type"]?.string == "range" {
                // A schema with only a lower bound above 100, or a step of 0, must not make an empty range or NaN.
                let fallbackStep = type == "integer" ? 1.0 : 0.1
                let step = input?["step"]?.double.flatMap { $0 > 0 && $0.isFinite ? $0 : nil } ?? fallbackStep
                let low = property["minimum"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 0
                let high = property["maximum"]?.double.flatMap { $0.isFinite ? $0 : nil } ?? 100
                control = .range(min: low, max: Swift.max(high, low + step), step: step)
            } else if type == "integer" || type == "number" {
                control = .number(integer: type == "integer")
            } else if type == "array" {
                control = .list
            } else {
                switch input?["type"]?.string {
                case "password": control = .password
                case "select" where input?["options"] != nil: control = .choice(options(input?["options"]))
                case "color": control = .color
                case "textarea": control = .multiline
                default: control = .text
                }
            }
            return ValveField(key: key, title: property["title"]?.string ?? key, detail: property["description"]?.string ?? "",
                              required: required.contains(key), defaultValue: property["default"] ?? .null, control: control,
                              nullable: types.contains("null"))
        }
    }

    /// False for a number field whose text isn't a number (sending it would silently reset it to the default).
    func accepts(_ value: JSONValue) -> Bool {
        guard case .number = control, case .string(let text) = value else { return true }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty || Double(trimmed) != nil
    }

    /// The value as the server takes it: lists typed as text are split on commas; an empty field that
    /// can be null is null.
    func outgoing(_ value: JSONValue) -> JSONValue {
        switch (control, value) {
        case (.list, .string(let text)):
            return .array(text.split(separator: ",").map { .string($0.trimmingCharacters(in: .whitespaces)) }.filter { $0.string?.isEmpty == false })
        case (.number(let integer), .string(let text)):
            guard let number = Double(text.trimmingCharacters(in: .whitespaces)) else { return .null }
            return .number(integer ? number.rounded() : number)
        case (_, .string("")) where nullable:
            return .null
        default:
            return value
        }
    }
}

private struct ValveRow: View {
    let field: ValveField
    @Binding var value: JSONValue

    /// Null means the plugin's own default, as in Open WebUI.
    private var isCustom: Binding<Bool> {
        Binding(get: { !value.isNull }, set: { custom in
            if !custom { value = .null; return }
            switch field.control {
            case .list: value = .string((field.defaultValue.array ?? []).compactMap { $0.string ?? $0.double?.formatted() }.joined(separator: ", "))
            case .multiChoice: value = field.defaultValue.isNull ? .array([]) : field.defaultValue
            default: value = field.defaultValue.isNull ? .string("") : field.defaultValue
            }
        })
    }

    var body: some View {
        SheetField(field.title + (field.required ? " *" : ""), detail: field.detail.isEmpty ? nil : field.detail) {
            Picker(field.title, selection: isCustom) {
                Text(field.required ? "None" : "Default").tag(false)
                Text("Custom").tag(true)
            }
            .pickerStyle(.segmented).fixedSize()
        } below: {
            if !value.isNull { control.textFieldStyle(.plain) }
        }
    }

    private var text: Binding<String> {
        Binding(get: {
            if let string = value.string { return string }
            if let number = value.double { return number.formatted(.number.grouping(.never)) }
            if let list = value.array { return list.compactMap { $0.string ?? $0.double?.formatted() }.joined(separator: ", ") }
            return ""
        }, set: { value = .string($0) })
    }

    @ViewBuilder private var control: some View {
        switch field.control {
        case .toggle:
            Toggle(field.title, isOn: Binding(get: { value.bool ?? false }, set: { value = .bool($0) }))
                .labelsHidden().toggleStyle(.switch)
        case .choice(let options):
            Picker(field.title, selection: Binding(get: { value.string ?? value.double?.formatted() ?? "" }, set: { picked in
                // Numbers in an enum stay numbers.
                if case .number = field.defaultValue, let number = Double(picked) { value = .number(number) } else { value = .string(picked) }
            })) {
                ForEach(options, id: \.value) { Text($0.label).tag($0.value) }
            }
            .labelsHidden()
        case .multiChoice(let options):
            let chosen = Set((value.array ?? []).compactMap(\.string))
            VStack(alignment: .leading, spacing: 4) {
                ForEach(options, id: \.value) { option in
                    Toggle(option.label, isOn: Binding(get: { chosen.contains(option.value) }, set: { on in
                        var next = (value.array ?? []).compactMap(\.string).filter { $0 != option.value }
                        if on { next.append(option.value) }
                        value = .array(next.map { .string($0) })
                    }))
                }
            }
        case .password:
            SecureField(field.title, text: text).labelsHidden()
        case .range(let min, let max, let step):
            HStack {
                Slider(value: Binding(get: { value.double ?? min }, set: { value = .number(($0 / step).rounded() * step) }),
                       in: min...max)
                Text((value.double ?? min).formatted()).monospacedDigit().frame(minWidth: 44, alignment: .trailing)
            }
        case .color:
            ColorPicker(field.title, selection: Binding(get: { Color(hex: value.string ?? "") ?? .black },
                                                        set: { value = .string($0.hexString) }), supportsOpacity: false)
                .labelsHidden()
        case .number:
            TextField(field.title, text: text, prompt: Text("A number")).labelsHidden()
        case .list:
            TextField("Comma-separated", text: text, prompt: Text("Comma-separated")).labelsHidden()
        case .multiline:
            TextField(field.title, text: text, prompt: Text("Value"), axis: .vertical).lineLimit(3...8).labelsHidden()
        case .text:
            TextField(field.title, text: text, prompt: Text("Value")).labelsHidden()
        }
    }
}

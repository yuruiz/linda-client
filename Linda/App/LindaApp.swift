import SwiftUI

@main
struct LindaApp: App {
    @State private var app = AppModel()

    #if os(macOS)
    @StateObject private var updater = AppUpdater()
    #endif

    #if DEBUG && os(macOS)
    init() {
        // LINDA_OP_PROBE: can op start in this build (for example under the App Sandbox)?
        guard ProcessInfo.processInfo.environment["LINDA_OP_PROBE"] != nil else { return }
        setvbuf(stdout, nil, _IOLBF, 0)
        let secrets = app.secrets
        Task { @MainActor in
            print("CHECK sandboxed:", ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil)
            print("CHECK op probe:", await secrets.probe())
        }
    }
    #endif
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup(id: "main") {
            RootView()
                .environment(app)
                .environment(app.look)
                // A theme's accent for every control; without one the accent stays as it was (nil leaves it alone).
                .tint(app.look.theme?.accent)
                .preferredColorScheme(app.effectiveColorScheme)
                #if os(macOS)
                .environmentObject(updater)
                .background(ThemedWindow(theme: app.look.theme))
                #endif
                .task { await app.start() }
                #if os(macOS)
                .onAppear {
                    HistoryGestures.install(app); QuickAsk.shared.install(app); DebugSnapshot.schedule()
                    #if DEBUG
                    Automation.start(app)
                    #endif
                }
                .background(OpenWindowHook())
                #endif
                .onChange(of: scenePhase) { _, phase in
                    // Pick up server-side changes (new models, plugins, terminals) when coming back.
                    // iPhone: a background refresh just after the next automation run, to tell about it.
                    if phase == .background { AutomationWatcher.shared.scheduleBackgroundCheck() }
                    if phase == .active {
                        // A launch that couldn't reach the server tries again.
                        Task { await app.retryIfOffline() }
                        app.resyncAfterResume()
                        Task { await app.refresh(force: false) }
                    }
                }
        }
        #if os(macOS)
        .defaultSize(width: 1180, height: 780)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
            CommandGroup(replacing: .newItem) {
                Button("New Chat") { app.newChat() }
                    .keyboardShortcut("n")
            }
            CommandGroup(before: .sidebar) {
                Button("Back") { app.goBack() }
                    .keyboardShortcut("[")
                    .disabled(!app.canGoBack)
                Button("Forward") { app.goForward() }
                    .keyboardShortcut("]")
                    .disabled(!app.canGoForward)
                Divider()
            }
            CommandGroup(after: .toolbar) {
                Button("Refresh from Server") { Task { await app.refresh() } }
                    .keyboardShortcut("r")
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { app.openSettings() }
                    .keyboardShortcut(",")
            }
        }
        #endif
    }
}

#if os(macOS)
/// Lets the menu bar item reopen the main window after it was closed.
private struct OpenWindowHook: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onAppear { QuickAsk.shared.openMainWindow = { openWindow(id: "main") } }
    }
}
#endif

struct RootView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        switch app.phase {
        case .starting:
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        case .signedOut:
            SignInView()
        case .signedIn:
            MainView()
        case .offline:
            OfflineView()
        }
    }
}

/// The saved session couldn't be checked: offer a retry, or a way back to the sign-in form.
private struct OfflineView: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        ContentUnavailableView {
            Label("Can't Reach the Server", systemImage: "wifi.exclamationmark")
        } description: {
            Text(app.lastError ?? "Check your connection and try again.")
        } actions: {
            Button("Retry") { Task { await app.retryIfOffline() } }
                .prominentButton()
                .keyboardShortcut(.defaultAction)
            Button("Use Another Account") { Task { await app.signOut() } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

#if os(macOS)
import AppKit

/// Mouse back/forward buttons and trackpad page swipes move through history, as in browsers.
enum HistoryGestures {
    private static var monitor: Any?

    static func install(_ app: AppModel) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .swipe]) { event in
            switch event.type {
            case .otherMouseDown where event.buttonNumber == 3: app.goBack(); return nil
            case .otherMouseDown where event.buttonNumber == 4: app.goForward(); return nil
            case .swipe where event.deltaX > 0: app.goBack(); return nil
            case .swipe where event.deltaX < 0: app.goForward(); return nil
            default: return event
            }
        }
    }
}
#endif

#if os(macOS)
/// DEBUG: LINDA_SNAPSHOT=<seconds> prints PNGs (base64) of the main window to stdout every
/// few seconds, so changes can be checked without taking over the screen.
enum DebugSnapshot {
    static func schedule() {
        #if DEBUG
        guard let value = ProcessInfo.processInfo.environment["LINDA_SNAPSHOT"], let delay = Double(value) else { return }
        for i in 0..<6 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(i) * 4) { save(index: i) }
        }
        // LINDA_DRAG="x1,y1,x2,y2": drags the mouse across the window (top-left points) before the second snapshot.
        if let spec = ProcessInfo.processInfo.environment["LINDA_DRAG"] {
            let n = spec.split(separator: ",").compactMap { Double($0) }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 2) {
                guard n.count == 4, let w = NSApp.windows.first(where: { $0.contentView != nil && $0.frame.height > 300 && $0.isVisible }) else { return }
                let h = w.contentView!.frame.height
                w.makeKeyAndOrderFront(nil)
                func event(_ type: NSEvent.EventType, _ x: Double, _ y: Double) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: h - y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                }
                if let e = event(.leftMouseDown, n[0], n[1]) { NSApp.postEvent(e, atStart: false) }
                for step in 1...10 {
                    let t = Double(step) / 10
                    if let e = event(.leftMouseDragged, n[0] + (n[2] - n[0]) * t, n[1] + (n[3] - n[1]) * t) { NSApp.postEvent(e, atStart: false) }
                }
                if let e = event(.leftMouseUp, n[2], n[3]) { NSApp.postEvent(e, atStart: false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { print("LINDA dragged; first responder:", String(describing: w.firstResponder.map { type(of: $0) }), (w.firstResponder as? NSTextView).map { $0.selectedRange().length } ?? -1) }
            }
        }
        // LINDA_RESIZE: resize the window between snapshots and log the frames it ends up with.
        if ProcessInfo.processInfo.environment["LINDA_RESIZE"] != nil {
            let sizes: [CGSize] = [CGSize(width: 1500, height: 900), CGSize(width: 1000, height: 700), CGSize(width: 760, height: 600), CGSize(width: 1300, height: 820), CGSize(width: 1100, height: 760)]
            for (i, size) in sizes.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay + Double(i) * 4 + 2) {
                    guard let w = NSApp.windows.first(where: { $0.contentView != nil && $0.frame.height > 300 && $0.isVisible }) else { return }
                    w.setFrame(NSRect(origin: w.frame.origin, size: size), display: true, animate: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                        print("LINDA resize asked \(size) got \(w.frame.size) min \(w.minSize) contentMin \(w.contentMinSize)")
                    }
                }
            }
        }
        #endif
    }

    static func save(index: Int) {
        guard let main = NSApp.windows.first(where: { $0.contentView != nil && $0.frame.height > 300 && $0.isVisible }),
              case let window = main.attachedSheet ?? main,
              let view = window.contentView?.superview ?? window.contentView,
              let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        // Printed rather than saved: the sandboxed container isn't readable from outside.
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        print("LINDA snapshot \(index) " + png.base64EncodedString())
    }
}
#endif

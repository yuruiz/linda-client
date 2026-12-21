import Foundation

/// Minimal Socket.IO (Engine.IO v4, WebSocket transport) client for Open WebUI's
/// `/ws/socket.io` endpoint. Open WebUI streams replies, titles and status
/// updates as `events` messages to the signed-in user's room.
@Observable
final class SocketClient {
    private(set) var sessionId: String?
    private(set) var isConnected = false

    /// Called for every `events` payload: `{chat_id, message_id, data: {type, data}}`.
    var onEvent: ((JSONValue) -> Void)?
    /// Events sent under their own name rather than as `events` (`automation:result`).
    var onNamed: ((String, JSONValue) -> Void)?
    /// Called for `events` the server waits on (tool confirmations, input requests). Call the reply once.
    var onCall: ((JSONValue, @escaping (JSONValue) -> Void) -> Void)?
    /// Called after the socket connects again following a drop: events sent in the gap are lost, so
    /// anything shown from them (the chat list, a streaming reply) should be reloaded.
    var onReconnect: (() -> Void)?
    /// Called when the server disconnects or refuses the socket (`41` / `44`), giving the owner a chance
    /// to refresh an expired access token before reconnecting.
    var onAuthFailure: (() async -> String?)?
    #if DEBUG
    /// Observed by tests to verify outgoing Engine.IO / Socket.IO frames.
    var onOutgoingPacket: ((String) -> Void)?
    var hasScheduledReconnect: Bool { reconnectTask != nil }
    var currentReconnectAttempt: Int { reconnectAttempt }
    #endif

    /// The token currently used for handshakes and `user-join`.
    var currentToken: String? { token }

    private var task: URLSessionWebSocketTask?
    private var baseURL: URL?
    private var token: String?
    private var reconnectAttempt = 0
    private var stopped = true
    private var connectWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    /// The pending reconnect after a drop; cancelled by a newer connect or a disconnect.
    private var reconnectTask: Task<Void, Never>?
    /// Tells Open WebUI this session is alive; without it the server drops the session from its pool
    /// after about two minutes, and tool approvals and input requests addressed to it fail.
    private var heartbeatTask: Task<Void, Never>?
    /// Notices a connection that went quiet (sleep, network change) and reconnects.
    private var watchdogTask: Task<Void, Never>?
    private var lastPacket = Date()
    /// From the Engine.IO open packet: how often the server pings and how long it waits for a pong.
    private var pingInterval: TimeInterval = 25
    private var pingTimeout: TimeInterval = 20
    /// Whether the socket has had a session since `connect`; the next one is a reconnect.
    private var hadSession = false

    func connect(baseURL: URL, token: String) {
        self.baseURL = baseURL
        self.token = token
        stopped = false
        hadSession = false
        reconnectAttempt = 0
        open()
    }

    /// Updates the access token after a renewable session refresh. If the socket is currently
    /// connected, re-authenticates the live connection in place via `user-join` so Open WebUI's
    /// periodic socket auth check sees the fresh token without dropping the connection.
    func updateToken(_ newToken: String) {
        guard token != newToken else { return }
        token = newToken
        guard !stopped, isConnected else { return }
        emit("user-join", ["auth": ["token": .string(newToken)]])
    }

    func disconnect() {
        stopped = true
        reconnectTask?.cancel(); reconnectTask = nil
        stopTimers()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        isConnected = false
        sessionId = nil
        flushWaiters()
    }

    /// Reconnects at once instead of waiting out the backoff, for when the app comes back to the
    /// foreground or the network changes. A connection that is up and still hearing from the server stays.
    func reconnectNow() {
        guard !stopped else { return }
        if sessionId != nil, Date().timeIntervalSince(lastPacket) < pingInterval + pingTimeout { return }
        reconnectAttempt = 0
        open()
    }

    /// Returns once the socket has a session id, or after `timeout` without one.
    func waitUntilConnected(timeout: Duration = .seconds(5)) async {
        if sessionId != nil || stopped { return }
        let id = UUID()
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resumeWaiter(id)
        }
        await withCheckedContinuation { connectWaiters[id] = $0 }
        timer.cancel()
    }

    private func resumeWaiter(_ id: UUID) {
        connectWaiters.removeValue(forKey: id)?.resume()
    }

    private func flushWaiters() {
        let waiters = connectWaiters
        connectWaiters = [:]
        waiters.values.forEach { $0.resume() }
    }

    private func stopTimers() {
        heartbeatTask?.cancel(); heartbeatTask = nil
        watchdogTask?.cancel(); watchdogTask = nil
    }

    private func open() {
        guard let baseURL, !stopped else { return }
        reconnectTask?.cancel(); reconnectTask = nil
        stopTimers()
        // One socket at a time: a connection still open (or half-open) is closed first.
        if let old = task {
            self.task = nil
            old.cancel(with: .goingAway, reason: nil)
        }
        isConnected = false
        sessionId = nil
        var components = URLComponents(url: baseURL.appending(path: "/ws/socket.io/"), resolvingAgainstBaseURL: false)!
        components.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        components.queryItems = [URLQueryItem(name: "EIO", value: "4"), URLQueryItem(name: "transport", value: "websocket")]
        let task = URLSession.shared.webSocketTask(with: components.url!)
        // Events carry whole replies, sources and tool results; the 1 MiB default would drop the socket.
        task.maximumMessageSize = 64 * 1024 * 1024
        self.task = task
        lastPacket = Date()
        task.resume()
        receive(on: task)
        startWatchdog(for: task)
    }

    /// Reconnects when nothing (not even a ping) has arrived for longer than the server allows.
    private func startWatchdog(for task: URLSessionWebSocketTask) {
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled, self.task === task else { return }
                if Date().timeIntervalSince(self.lastPacket) > self.pingInterval + self.pingTimeout {
                    task.cancel(with: .goingAway, reason: nil)
                    self.scheduleReconnect()
                    return
                }
            }
        }
    }

    private func receive(on task: URLSessionWebSocketTask) {
        weak let weakSelf = self
        task.receive { result in
            Task { @MainActor in
                guard let self = weakSelf, self.task === task else { return }
                self.lastPacket = Date()
                switch result {
                case .success(.string(let text)):
                    self.handle(text)
                    self.receive(on: task)
                case .success:
                    self.receive(on: task)
                case .failure:
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func scheduleReconnect(refreshAuth: Bool = false) {
        isConnected = false
        sessionId = nil
        stopTimers()
        if let old = task { task = nil; old.cancel(with: .goingAway, reason: nil) }
        // Whoever waits for a connection shouldn't wait out the backoff.
        flushWaiters()
        guard !stopped else { return }
        reconnectAttempt += 1
        let immediateAuth = refreshAuth && onAuthFailure != nil && reconnectAttempt == 1
        let delay = immediateAuth ? 0.0 : min(30.0, pow(2.0, Double(min(reconnectAttempt, 5))))
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard let self, !Task.isCancelled, !self.stopped else { return }
            if refreshAuth, let onAuthFailure = self.onAuthFailure {
                let refreshed = await onAuthFailure()
                guard !Task.isCancelled, !self.stopped else { return }
                if let refreshed, !refreshed.isEmpty {
                    self.token = refreshed
                } else if immediateAuth {
                    // Transient refresh failure (5xx/offline): retry with exponential backoff.
                    self.scheduleReconnect(refreshAuth: true)
                    return
                }
            }
            self.open()
        }
    }

    /// Open WebUI's web app sends `heartbeat` every 30 seconds to keep its session in the server's pool.
    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.emit("heartbeat", [:])
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    /// Tells Open WebUI the person has read a chat up to now, as the web app does when a chat opens,
    /// is left or gets a reply while open. The server answers with a `chat:list` event.
    func markChatRead(_ chatId: String) {
        guard isConnected else { return }
        emit("events:chat", ["chat_id": .string(chatId), "data": ["type": "last_read_at"]])
    }

    private func write(_ text: String) {
        #if DEBUG
        onOutgoingPacket?(text)
        #endif
        task?.send(.string(text)) { _ in }
    }

    private func emit(_ event: String, _ payload: JSONValue) {
        guard let data = try? JSONEncoder().encode(JSONValue.array([.string(event), payload])),
              let text = String(data: data, encoding: .utf8) else { return }
        write("42" + text)
    }

    func handle(_ packet: String) {
        guard let type = packet.first else { return }
        let body = String(packet.dropFirst())
        switch type {
        case "0": // Engine.IO open → connect to the default namespace with our token.
            if let open = try? JSONDecoder().decode(JSONValue.self, from: Data(body.utf8)) {
                if let ms = open["pingInterval"]?.double, ms > 0 { pingInterval = ms / 1000 }
                if let ms = open["pingTimeout"]?.double, ms > 0 { pingTimeout = ms / 1000 }
            }
            let auth = try? JSONEncoder().encode(JSONValue.object(["token": .string(token ?? "")]))
            write("40" + (auth.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"))
        case "2": // ping
            write("3")
        case "4": // Socket.IO message
            handleSocketIO(body)
        default:
            break
        }
    }

    private func handleSocketIO(_ body: String) {
        guard let kind = body.first else { return }
        let payload = String(body.dropFirst())
        switch kind {
        case "0": // namespace connected
            let json = try? JSONDecoder().decode(JSONValue.self, from: Data(payload.utf8))
            sessionId = json?["sid"]?.string
            isConnected = true
            reconnectAttempt = 0
            emit("user-join", ["auth": ["token": .string(token ?? "")]])
            startHeartbeat()
            flushWaiters()
            if hadSession { onReconnect?() }
            hadSession = true
        case "2": // event, with an ack id in front when the server waits for an answer
            let ackDigits = payload.prefix { $0.isNumber }
            let rest = payload.dropFirst(ackDigits.count)
            guard let json = try? JSONDecoder().decode(JSONValue.self, from: Data(rest.utf8)),
                  let name = json[0]?.string, let data = json[1] else { return }
            guard name == "events" else {
                if ackDigits.isEmpty { onNamed?(name, data) }
                return
            }
            if let ack = Int(ackDigits) {
                var answered = false
                let reply: (JSONValue) -> Void = { [weak self] value in
                    guard !answered, let encoded = try? JSONEncoder().encode(JSONValue.array([value])),
                          let text = String(data: encoded, encoding: .utf8) else { return }
                    answered = true
                    self?.write("43\(ack)" + text)
                }
                if let onCall { onCall(data, reply) } else { reply(.null) }
            } else {
                onEvent?(data)
            }
        case "1": // Server disconnect (role/password change, or expired token on periodic socket auth).
            if onAuthFailure != nil {
                scheduleReconnect(refreshAuth: true)
            } else {
                reconnectAttempt = 0
                open()
            }
        case "4": // Connect error (bad or expired token, or transient server restart).
            scheduleReconnect(refreshAuth: onAuthFailure != nil)
        default:
            break
        }
    }
}

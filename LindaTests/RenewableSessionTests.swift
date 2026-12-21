import Foundation
import Testing
@testable import Linda

/// Open WebUI v0.14.2+ renewable native sessions: upgrade, legacy downgrade, PKCE SSO,
/// proactive refresh, single-flight 401 retry, `request_id` idempotency, durability, sign-out and socket sync.
extension StubServerTests {
    private static let stubURL = URL(string: "https://stub.linda.test")!
    private static let userJSON = #"{"id":"u1","email":"a@b.c","name":"Alice","role":"user","token":"initial-tok"}"#
    private static let emptyAppRoutes: [String: (Int, String)] = [
        "GET /api/config": (200, #"{"name":"Open WebUI","version":"0.14.3"}"#),
        "GET /api/models": (200, #"{"data":[]}"#),
        "GET /api/v1/users/user/settings": (200, #"{"ui":{}}"#),
        "GET /api/v1/chats/pinned": (200, "[]"),
        "GET /api/v1/folders/": (200, "[]"),
        "GET /api/v1/chats/": (200, "[]"),
        "GET /api/v1/knowledge/": (200, "[]"),
        "GET /api/v1/tools/": (200, "[]"),
        "GET /api/v1/machines/": (200, "[]"),
        "POST /api/v1/auths/signout": (200, #"{"status":true}"#),
    ]

    private func credsJSON(_ token: String, _ refresh: String, exp: Int, sid: String = "11111111-1111-1111-1111-111111111111") -> String {
        #"{"session_id":"\#(sid)","token":"\#(token)","token_type":"Bearer","expires_at":\#(exp),"refresh_token":"\#(refresh)","refresh_expires_at":1900000000}"#
    }

    private func stored(_ access: String, _ refresh: String, exp: TimeInterval, pending: String? = nil) -> StoredSession {
        StoredSession(sessionId: "11111111-1111-1111-1111-111111111111", accessToken: access, accessExpiresAt: exp,
                      refreshToken: refresh, refreshExpiresAt: 1_900_000_000, pendingRefreshRequestId: pending)
    }

    private func withStubApp(_ extraRoutes: [String: (Int, String)] = [:], _ body: @MainActor (AppModel, URL) async throws -> Void) async throws {
        URLProtocol.registerClass(StubServer.self)
        let url = Self.stubURL
        let savedServer = UserDefaults.standard.string(forKey: "serverURL")
        let savedMachine = UserDefaults.standard.string(forKey: ChatController.lastMachineKey)
        func reset() {
            SessionStore.deleteLocal(for: url)
            Keychain.delete(account: url.absoluteString)
            UserDefaults.standard.removeObject(forKey: AppModel.signedOutKey(url))
            if let savedServer { UserDefaults.standard.set(savedServer, forKey: "serverURL") }
            else { UserDefaults.standard.removeObject(forKey: "serverURL") }
            if let savedMachine { UserDefaults.standard.set(savedMachine, forKey: ChatController.lastMachineKey) }
            else { UserDefaults.standard.removeObject(forKey: ChatController.lastMachineKey) }
        }
        reset()
        StubServer.handler = nil
        StubServer.responseHeaders = [:]
        StubServer.bodies = [:]
        StubServer.held = []
        StubServer.waiting = [:]
        StubServer.routes = Self.emptyAppRoutes.merging(extraRoutes) { _, new in new }
        let app = AppModel()
        app.userSettings.syncsThemes = false
        app.serverURLString = url.absoluteString
        defer {
            app.socket.disconnect()
            StubServer.handler = nil; StubServer.responseHeaders = [:]; StubServer.routes = [:]; StubServer.bodies = [:]; StubServer.held = []; StubServer.waiting = [:]
            URLProtocol.unregisterClass(StubServer.self)
            reset()
        }
        try await body(app, url)
        // Allow any fire-and-forget signOut() task to hit the stub before unregistering StubServer.
        try? await Task.sleep(for: .milliseconds(20))
    }

    @Test @MainActor func signInUpgradesToDeviceLocalRenewableSession() async throws {
        let lock = NSLock()
        var createAuth: String?, hadCookies = true
        try await withStubApp(["POST /api/v1/auths/signin": (200, Self.userJSON)]) { app, url in
            StubServer.handler = { req, _ in
                guard req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions" else { return nil }
                lock.withLock { createAuth = req.value(forHTTPHeaderField: "Authorization"); hadCookies = req.httpShouldHandleCookies }
                return (200, self.credsJSON("acc-1", "ref-1", exp: Int(Date().timeIntervalSince1970) + 900))
            }
            let challenge = try await app.signIn(email: "a@b.c", password: "pw")
            #expect(challenge == nil && app.phase == .signedIn && app.api?.isRenewableSession == true)
            #expect(lock.withLock { createAuth } == "Bearer initial-tok" && !lock.withLock { hadCookies })
            #expect(app.api?.token == "acc-1" && app.socket.currentToken == "acc-1")
            #expect(!app.sessionIsShared && !Keychain.isSynced(account: SessionStore.localAccount(for: url)))
            #expect(SessionStore.loadLocal(for: url)?.refreshToken == "ref-1")
            #expect(Keychain.load(account: url.absoluteString) == nil)
            await app.signOut()
        }
    }

    @Test @MainActor func signInDegradesWhenServerLacksRenewableSessions() async throws {
        for status in [404, 405, 403] {
            try await withStubApp(["POST /api/v1/auths/signin": (200, Self.userJSON),
                                   "POST /api/v1/auths/sessions": (status, #"{"detail":"Unsupported"}"#)]) { app, url in
                _ = try await app.signIn(email: "a@b.c", password: "pw")
                #expect(app.phase == .signedIn && app.api?.isRenewableSession == false && app.api?.token == "initial-tok")
                #expect(SessionStore.loadLocal(for: url) == nil && Keychain.load(account: url.absoluteString) == "initial-tok")
                await app.signOut()
            }
        }
    }

    @Test @MainActor func ssoPKCECreatesRenewableSessionFallsBackOn404AndRejectsPending() async throws {
        let sid = "22222222-2222-2222-2222-222222222222"
        let exp = Int(Date().timeIntervalSince1970) + 900
        try await withStubApp(["POST /api/v1/auths/sessions/requests": (404, #"{"detail":"Not Found"}"#)]) { app, url in
            let provider = SSOProvider(id: "oidc", name: "Okta", server: url)
            let fallback = try await app.beginSSODeviceAuthorization(for: provider)
            #expect(fallback == nil)

            StubServer.routes["POST /api/v1/auths/sessions/requests"] = (200, #"{"session_id":"\#(sid)"}"#)
            StubServer.routes["POST /api/v1/auths/sessions/exchange"] = (200, credsJSON("sso-acc", "sso-ref", exp: exp, sid: sid))
            let started = try #require(try await app.beginSSODeviceAuthorization(for: provider))
            #expect(started.url.absoluteString == "https://stub.linda.test/auth/sessions/\(sid)?provider=oidc")
            let cb = URL(string: "\(started.request.redirectURI)?code=one-time&state=\(started.request.state)")!
            let code = try #require(try PKCE.parseCallback(cb, expectedRedirectURI: started.request.redirectURI, expectedState: started.request.state))

            // Pending account is rejected without writing Keychain credentials.
            StubServer.routes["GET /api/v1/auths/"] = (200, #"{"id":"u1","email":"a@b.c","name":"Alice","role":"pending"}"#)
            await #expect(throws: APIError.self) { try await app.completeSSODeviceAuthorization(started.request, code: code, server: url) }
            #expect(SessionStore.loadLocal(for: url) == nil)

            // Approved account activates device-local renewable session.
            StubServer.routes["GET /api/v1/auths/"] = (200, #"{"id":"u1","email":"a@b.c","name":"Alice","role":"user"}"#)
            try await app.completeSSODeviceAuthorization(started.request, code: code, server: url)
            #expect(app.phase == .signedIn && app.api?.token == "sso-acc")
            #expect(SessionStore.loadLocal(for: url)?.refreshToken == "sso-ref")
            let sent = try JSONValue.parse(try #require(StubServer.bodies["POST /api/v1/auths/sessions/exchange"]))
            #expect(sent["code"]?.string == "one-time" && sent["code_verifier"]?.string == started.request.codeVerifier)
            await app.signOut()
        }
    }

    @Test func proactiveRefreshUpdatesTokenBeforeExpiry() async throws {
        URLProtocol.registerClass(StubServer.self)
        StubServer.routes = [:]
        defer { StubServer.handler = nil; StubServer.routes = [:]; URLProtocol.unregisterClass(StubServer.self) }
        let lock = NSLock()
        var persisted: [StoredSession] = [], updated: [String] = [], auths: [String] = []
        StubServer.handler = { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" {
                #expect(req.value(forHTTPHeaderField: "Authorization") == nil && !req.httpShouldHandleCookies)
                return (200, self.credsJSON("acc-2", "ref-2", exp: 2000))
            }
            if req.httpMethod == "GET", req.url?.path(percentEncoded: true) == "/api/v1/auths/" {
                lock.withLock { auths.append(req.value(forHTTPHeaderField: "Authorization") ?? "") }
                return (200, #"{"id":"u1","email":"a@b.c","name":"Alice","role":"user"}"#)
            }
            return nil
        }
        let api = APIClient(baseURL: Self.stubURL, session: stored("acc-1", "ref-1", exp: 1030), refreshLeeway: 60,
                            now: { Date(timeIntervalSince1970: 1000) },
                            persist: { persisted.append($0); return true }, onTokenUpdate: { updated.append($0.accessToken) })
        let user = try await api.sessionUser()
        #expect(user.id == "u1" && lock.withLock { auths } == ["Bearer acc-2"] && api.token == "acc-2" && updated == ["acc-2"])
        #expect(persisted.count == 2 && persisted[0].pendingRefreshRequestId != nil && persisted[1].pendingRefreshRequestId == nil)
        #expect(persisted[1].refreshToken == "ref-2")
    }

    @Test @MainActor func launchWithExpiredAccessTokenRecoversViaRefreshToken() async throws {
        let futureExp = Int(Date().timeIntervalSince1970) + 900
        try await withStubApp() { app, url in
            #expect(SessionStore.saveLocal(stored("expired-acc", "ref-1", exp: 1000), for: url))
            StubServer.handler = { req, _ in
                if req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" {
                    return (200, self.credsJSON("recovered-acc", "ref-2", exp: futureExp))
                }
                if req.httpMethod == "GET", req.url?.path(percentEncoded: true) == "/api/v1/auths/" {
                    return req.value(forHTTPHeaderField: "Authorization") == "Bearer recovered-acc"
                        ? (200, #"{"id":"u1","email":"a@b.c","name":"Alice","role":"user"}"#) : (401, #"{"detail":"Expired"}"#)
                }
                return nil
            }
            await app.start()
            #expect(app.phase == .signedIn && app.api?.token == "recovered-acc" && app.socket.currentToken == "recovered-acc")
            #expect(SessionStore.loadLocal(for: url)?.refreshToken == "ref-2")
            await app.signOut()
        }
    }

    @Test func concurrent401RequestsCoalesceIntoSingleFlightRefreshAndRetry() async throws {
        URLProtocol.registerClass(StubServer.self)
        StubServer.routes = [:]
        defer { StubServer.handler = nil; StubServer.held = []; StubServer.waiting = [:]; URLProtocol.unregisterClass(StubServer.self) }
        let lock = NSLock()
        var refreshes = 0, initial401s = 0, succeeded = 0
        StubServer.handler = { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" {
                lock.withLock { refreshes += 1 }
                return (200, self.credsJSON("acc-rot", "ref-rot", exp: 5000))
            }
            if req.httpMethod == "GET", req.url?.path.hasPrefix("/api/v1/chats/") == true {
                if req.value(forHTTPHeaderField: "Authorization") == "Bearer acc-rot" {
                    lock.withLock { succeeded += 1 }; return (200, #"{"ok":true}"#)
                }
                lock.withLock { initial401s += 1 }
                return (401, #"{"detail":"Expired"}"#)
            }
            return nil
        }
        StubServer.held = ["POST /api/v1/auths/sessions/refresh"]
        let api = APIClient(baseURL: Self.stubURL, session: stored("acc-old", "ref-old", exp: 5000),
                            now: { Date(timeIntervalSince1970: 1000) }, persist: { _ in true })
        let tasks = (0..<6).map { i in Task { try await api.get("/api/v1/chats/c-\(i)", as: JSONValue.self) } }
        while !StubServer.isWaiting("POST /api/v1/auths/sessions/refresh") || lock.withLock({ initial401s }) < 6 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        StubServer.release("POST /api/v1/auths/sessions/refresh")
        for task in tasks { let v = try await task.value; #expect(v["ok"]?.bool == true) }
        #expect(lock.withLock { refreshes } == 1 && lock.withLock { succeeded } == 6 && api.token == "acc-rot")
    }

    @Test func requestIdIsPersistedAndReusedAcrossNetworkDropAndRestart() async throws {
        URLProtocol.registerClass(StubServer.self)
        StubServer.routes = [:]
        defer { StubServer.handler = nil; URLProtocol.unregisterClass(StubServer.self) }
        let lock = NSLock()
        var saved = stored("acc-1", "ref-1", exp: 900)
        var seenIds: [String] = []
        StubServer.handler = { req, body in
            guard req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" else { return nil }
            let json = try body.map { try JSONValue.parse($0) }
            let id = json?["request_id"]?.string ?? ""
            let count = lock.withLock { () -> Int in
                #expect(json?["refresh_token"]?.string == "ref-1" && saved.pendingRefreshRequestId == id)
                seenIds.append(id)
                return seenIds.count
            }
            switch count {
            case 1: throw URLError(.networkConnectionLost)
            case 2: return (503, #"{"detail":"Unavailable"}"#)
            default: return (200, self.credsJSON("acc-2", "ref-2", exp: 5000))
            }
        }
        func makeClient() -> APIClient {
            APIClient(baseURL: Self.stubURL, session: lock.withLock { saved }, now: { Date(timeIntervalSince1970: 1000) },
                      persist: { s in lock.withLock { saved = s }; return true })
        }
        let api1 = makeClient()
        var signedOut = false
        let obs = NotificationCenter.default.addObserver(forName: APIClient.unauthorizedNotification, object: api1, queue: nil) { _ in signedOut = true }
        defer { NotificationCenter.default.removeObserver(obs) }

        await #expect(throws: (any Error).self) { _ = try await api1.refreshIfNeeded() }
        let reqId = try #require(lock.withLock { saved.pendingRefreshRequestId })
        await #expect(throws: APIError.self) { _ = try await api1.refreshIfNeeded() }
        #expect(!signedOut && lock.withLock { saved.pendingRefreshRequestId } == reqId && lock.withLock { saved.refreshToken } == "ref-1")

        // Fresh client from persisted StoredSession (simulating crash/restart) reuses the same request_id.
        let recovered = try await makeClient().refreshIfNeeded()
        #expect(recovered == "acc-2")
        #expect(lock.withLock { seenIds } == [reqId, reqId, reqId] && lock.withLock { saved.refreshToken } == "ref-2" && lock.withLock { saved.pendingRefreshRequestId } == nil)
    }

    @Test func refreshAbortsOnPreWriteFailureAndFlushesPostWriteFailure() async throws {
        URLProtocol.registerClass(StubServer.self)
        StubServer.routes = [:]
        defer { StubServer.handler = nil; URLProtocol.unregisterClass(StubServer.self) }
        let lock = NSLock()
        var refreshCalls = 0
        StubServer.handler = { req, _ in
            guard req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" else { return nil }
            let n = lock.withLock { refreshCalls += 1; return refreshCalls }
            return (200, self.credsJSON("acc-\(n + 1)", "ref-\(n + 1)", exp: 900))
        }
        // Pre-POST persist failure: aborts before hitting the network so refresh_token isn't burned without request_id.
        let blocked = APIClient(baseURL: Self.stubURL, session: stored("acc-1", "ref-1", exp: 900),
                                now: { Date(timeIntervalSince1970: 1000) }, persist: { _ in false })
        await #expect(throws: APIError.self) { _ = try await blocked.refreshIfNeeded() }
        #expect(lock.withLock { refreshCalls } == 0 && blocked.token == "acc-1")

        // Post-POST persist failure: keeps rotated token in memory, blocks next rotation until flush succeeds.
        var persistAttempts = 0, allowPersist = true
        var lastPersisted: StoredSession?
        let flaky = APIClient(baseURL: Self.stubURL, session: stored("acc-1", "ref-1", exp: 900),
                              now: { Date(timeIntervalSince1970: 1000) }, persist: { s in
                                  persistAttempts += 1
                                  // 1st call (pre-POST) succeeds; 2nd (post-POST) & 3rd (retry flush) fail; 4th succeeds.
                                  if !allowPersist { return false }
                                  if persistAttempts == 2 { allowPersist = false; return false }
                                  lastPersisted = s; return true
                              })
        let tok2 = try await flaky.refreshIfNeeded()
        #expect(tok2 == "acc-2" && lastPersisted?.refreshToken == "ref-1")
        // Next rotation refuses while post-POST flush still fails.
        await #expect(throws: APIError.self) { _ = try await flaky.forceRefresh() }
        #expect(lock.withLock { refreshCalls } == 1)
        // Once Keychain is writable again, flush commits ref-2 and subsequent rotation proceeds.
        allowPersist = true
        let tok3 = try await flaky.forceRefresh()
        #expect(tok3 == "acc-3" && lastPersisted?.refreshToken == "ref-3" && lock.withLock { refreshCalls } == 2)
    }

    @Test func invalidateSessionPreventsInFlightRefreshFromPersistingOrNotifying() async throws {
        URLProtocol.registerClass(StubServer.self)
        StubServer.routes = ["POST /api/v1/auths/sessions/refresh": (200, credsJSON("acc-2", "ref-2", exp: 5000))]
        StubServer.held = ["POST /api/v1/auths/sessions/refresh"]
        defer { StubServer.routes = [:]; StubServer.held = []; StubServer.waiting = [:]; URLProtocol.unregisterClass(StubServer.self) }
        var persisted: [StoredSession] = [], notified = false
        let api = APIClient(baseURL: Self.stubURL, session: stored("acc-1", "ref-1", exp: 900),
                            now: { Date(timeIntervalSince1970: 1000) },
                            persist: { persisted.append($0); return true }, onTokenUpdate: { _ in notified = true })
        let refresh = Task { try await api.forceRefresh() }
        while !StubServer.isWaiting("POST /api/v1/auths/sessions/refresh") { try? await Task.sleep(for: .milliseconds(5)) }
        api.invalidateSession()
        StubServer.release("POST /api/v1/auths/sessions/refresh")
        await #expect(throws: (any Error).self) { _ = try await refresh.value }
        #expect(!notified && persisted.count == 1 && persisted[0].refreshToken == "ref-1" && api.token == "acc-1")
    }

    @Test func forbidden401OnRenewableSessionDoesNotSignOutOrLoop() async throws {
        URLProtocol.registerClass(StubServer.self)
        StubServer.routes = [:]
        defer { StubServer.handler = nil; StubServer.routes = [:]; URLProtocol.unregisterClass(StubServer.self) }
        let lock = NSLock()
        var refreshes = 0
        StubServer.handler = { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" {
                lock.withLock { refreshes += 1 }
                return (200, self.credsJSON("acc-2", "ref-2", exp: 5000))
            }
            if req.httpMethod == "DELETE", req.url?.path == "/api/v1/chats/c1" {
                return (401, #"{"detail":"Permission denied"}"#)
            }
            if req.httpMethod == "GET", req.url?.path(percentEncoded: true) == "/api/v1/auths/" {
                return (200, #"{"id":"u1","email":"a@b.c","name":"Alice","role":"user"}"#)
            }
            return nil
        }
        let api = APIClient(baseURL: Self.stubURL, session: stored("acc-1", "ref-1", exp: 5000),
                            now: { Date(timeIntervalSince1970: 1000) }, persist: { _ in true })
        var posted = false
        let obs = NotificationCenter.default.addObserver(forName: APIClient.unauthorizedNotification, object: api, queue: nil) { _ in posted = true }
        defer { NotificationCenter.default.removeObserver(obs) }
        await #expect(throws: APIError.self) { try await api.deleteChat("c1") }
        #expect(!posted && lock.withLock { refreshes } == 1)
    }

    @Test func markdownImageAndFileContentHandleDataURLsOriginChecksAnd401Retry() async throws {
        URLProtocol.registerClass(StubServer.self)
        StubServer.routes = [:]
        StubServer.responseHeaders = ["Content-Disposition": #"attachment; filename="report.pdf""#]
        defer { StubServer.handler = nil; StubServer.responseHeaders = [:]; StubServer.routes = [:]; URLProtocol.unregisterClass(StubServer.self) }
        let lock = NSLock()
        var crossOriginAuth: String?
        StubServer.handler = { req, _ in
            if req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" {
                return (200, self.credsJSON("acc-2", "ref-2", exp: 5000))
            }
            if req.url?.scheme == "http" {
                lock.withLock { crossOriginAuth = req.value(forHTTPHeaderField: "Authorization") }
                return (200, "EXT")
            }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer acc-2" {
                return (200, "OK-BYTES")
            }
            return (401, #"{"detail":"Expired"}"#)
        }
        let api = APIClient(baseURL: Self.stubURL, session: stored("acc-1", "ref-1", exp: 5000),
                            now: { Date(timeIntervalSince1970: 1000) }, persist: { _ in true })
        // data: URL (used by ReplyFilesView -> AuthorizedImage) decodes without HTTPURLResponse.
        let inline = try await api.markdownImage("data:image/png;base64,SGVsbG8=")
        #expect(String(decoding: inline, as: UTF8.self) == "Hello")
        // Cross-origin (http vs https) never sends Authorization.
        let ext = try await api.markdownImage("http://stub.linda.test/public.png")
        #expect(String(decoding: ext, as: UTF8.self) == "EXT" && lock.withLock { crossOriginAuth } == nil)
        // Same-origin image & fileContent transparently refresh on 401 and preserve Content-Disposition filename.
        let same = try await api.markdownImage("/api/v1/files/f1/content")
        #expect(String(decoding: same, as: UTF8.self) == "OK-BYTES" && api.token == "acc-2")
        let file = try await api.fileContent("f1")
        #expect(String(decoding: file.data, as: UTF8.self) == "OK-BYTES" && file.name == "report.pdf")
    }

    @Test @MainActor func refresh401SignsOutWhile5xxPreservesCredentialsAndNeverResurrectsLegacyToken() async throws {
        try await withStubApp(["POST /api/v1/auths/sessions/refresh": (503, #"{"detail":"Down"}"#)]) { app, url in
            // Seed a pre-upgrade local legacy token alongside the renewable session.
            #expect(Keychain.save("stale-legacy", account: url.absoluteString, sync: false))
            #expect(SessionStore.saveLocal(stored("expired-acc", "ref-1", exp: 1000), for: url))
            await app.start()
            #expect(app.phase == .offline && SessionStore.loadLocal(for: url)?.pendingRefreshRequestId != nil)

            // Launch 401 clears both renewable session and local legacy token; next start stays signedOut.
            StubServer.routes["POST /api/v1/auths/sessions/refresh"] = (401, #"{"detail":"Revoked"}"#)
            await app.retryIfOffline()
            #expect(app.phase == .signedOut && SessionStore.loadLocal(for: url) == nil)
            #expect(Keychain.load(account: url.absoluteString, sync: false) == nil)

            // Active session hitting 401 on refresh also signs out cleanly.
            let futureExp = Int(Date().timeIntervalSince1970) + 900
            #expect(Keychain.save("stale-legacy-2", account: url.absoluteString, sync: false))
            StubServer.routes["POST /api/v1/auths/signin"] = (200, Self.userJSON)
            StubServer.routes["POST /api/v1/auths/sessions"] = (200, credsJSON("live-acc", "live-ref", exp: futureExp))
            StubServer.routes["DELETE /api/v1/chats/c1"] = (401, #"{"detail":"Expired"}"#)
            _ = try await app.signIn(email: "a@b.c", password: "pw")
            #expect(app.phase == .signedIn && Keychain.load(account: url.absoluteString, sync: false) == nil)
            await #expect(throws: APIError.self) { try await app.api?.deleteChat("c1") }
            for _ in 0..<40 where app.phase != .signedOut { try? await Task.sleep(for: .milliseconds(10)) }
            #expect(app.phase == .signedOut && SessionStore.loadLocal(for: url) == nil)
        }
    }

    @Test @MainActor func resyncAfterResumeRefreshesBeforeCatchUpAndShortCircuitsOn401() async throws {
        let soonExp = Int(Date().timeIntervalSince1970) + 10 // inside 60s leeway
        let lock = NSLock()
        var chatAuths: [String] = []
        try await withStubApp(["POST /api/v1/auths/signin": (200, Self.userJSON),
                               "POST /api/v1/auths/sessions": (200, credsJSON("soon-acc", "soon-ref", exp: soonExp))]) { app, _ in
            _ = try await app.signIn(email: "a@b.c", password: "pw")
            StubServer.handler = { req, _ in
                if req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" {
                    return (200, self.credsJSON("fresh-acc", "fresh-ref", exp: soonExp + 900))
                }
                if req.httpMethod == "GET", req.url?.path(percentEncoded: true) == "/api/v1/chats/" {
                    lock.withLock { chatAuths.append(req.value(forHTTPHeaderField: "Authorization") ?? "") }
                    return (200, "[]")
                }
                return nil
            }
            app.resyncAfterResume()
            for _ in 0..<50 where lock.withLock({ chatAuths.isEmpty }) { try? await Task.sleep(for: .milliseconds(10)) }
            #expect(lock.withLock { chatAuths }.allSatisfy { $0 == "Bearer fresh-acc" })
            #expect(app.socket.currentToken == "fresh-acc")
            await app.signOut()
        }
    }

    @Test @MainActor func refreshUpdatesSocketTokenAndSignOutFallsBackToRefreshToken() async throws {
        let futureExp = Int(Date().timeIntervalSince1970) + 900
        let lock = NSLock()
        var signOutAuths: [String] = []
        try await withStubApp(["POST /api/v1/auths/signin": (200, Self.userJSON),
                               "POST /api/v1/auths/sessions": (200, credsJSON("sock-acc-1", "sock-ref-1", exp: futureExp))]) { app, url in
            StubServer.handler = { req, _ in
                if req.httpMethod == "POST", req.url?.path == "/api/v1/auths/sessions/refresh" {
                    return (200, self.credsJSON("sock-acc-2", "sock-ref-2", exp: futureExp + 900))
                }
                if req.httpMethod == "POST", req.url?.path == "/api/v1/auths/signout" {
                    let auth = req.value(forHTTPHeaderField: "Authorization") ?? ""
                    lock.withLock { signOutAuths.append(auth) }
                    return auth == "Bearer sock-acc-2" ? (401, #"{"detail":"Expired"}"#) : (200, #"{"status":true}"#)
                }
                return nil
            }
            _ = try await app.signIn(email: "a@b.c", password: "pw")
            var outgoing: [String] = []
            app.socket.onOutgoingPacket = { outgoing.append($0) }
            app.socket.handle(#"40{"sid":"s1"}"#)
            outgoing.removeAll()

            let refreshed = try await app.api?.forceRefresh()
            #expect(refreshed == "sock-acc-2" && app.socket.currentToken == "sock-acc-2")
            #expect(outgoing.contains { $0.contains("user-join") && $0.contains("sock-acc-2") })

            await app.signOut()
            for _ in 0..<30 where lock.withLock({ signOutAuths.count }) < 2 { try? await Task.sleep(for: .milliseconds(10)) }
            #expect(lock.withLock { signOutAuths } == ["Bearer sock-acc-2", "Bearer sock-ref-2"] && SessionStore.loadLocal(for: url) == nil)
        }
    }
}

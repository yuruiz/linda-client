import Foundation
import ImageIO
import UniformTypeIdentifiers

struct APIError: LocalizedError, Sendable {
    var status: Int
    var message: String
    var errorDescription: String? { message }
}

/// Thin async wrapper over Open WebUI's REST API.
final class APIClient: Sendable {
    static let defaultRefreshLeeway: TimeInterval = 60

    let baseURL: URL
    private let staticToken: String?
    private let refreshLeeway: TimeInterval
    private let now: () -> Date
    private let persistSession: ((StoredSession) -> Bool)?
    private let onTokenUpdate: ((StoredSession) -> Void)?
    private var storedSession: StoredSession?
    private var inFlightRefresh: Task<String, Error>?
    private var sessionInvalidated = false
    private var sessionNeedsPersist = false

    var token: String? { storedSession?.accessToken ?? staticToken }
    var isRenewableSession: Bool { storedSession?.isRenewable == true }
    var accessExpiresAt: TimeInterval? { storedSession?.accessExpiresAt }

    init(baseURL: URL, token: String?) {
        self.baseURL = baseURL
        self.staticToken = token
        self.refreshLeeway = Self.defaultRefreshLeeway
        self.now = { Date() }
        self.persistSession = nil
        self.onTokenUpdate = nil
    }

    init(baseURL: URL, session: StoredSession, refreshLeeway: TimeInterval = APIClient.defaultRefreshLeeway,
         now: @escaping () -> Date = { Date() }, persist: ((StoredSession) -> Bool)? = nil,
         onTokenUpdate: ((StoredSession) -> Void)? = nil) {
        self.baseURL = baseURL
        self.staticToken = nil
        self.storedSession = session
        self.refreshLeeway = refreshLeeway
        self.now = now
        self.persistSession = persist ?? { SessionStore.saveLocal($0, for: baseURL) }
        self.onTokenUpdate = onTokenUpdate
    }

    func withToken(_ token: String?) -> APIClient { APIClient(baseURL: baseURL, token: token) }

    /// Flushes any rotated credentials whose previous Keychain write failed.
    @discardableResult
    private func flushPendingPersist() -> Bool {
        guard sessionNeedsPersist, let session = storedSession else { return true }
        guard persistSession?(session) != false else { return false }
        sessionNeedsPersist = false
        return true
    }

    /// Proactively refreshes when within `refreshLeeway` of `accessExpiresAt`.
    @discardableResult
    func refreshIfNeeded() async throws -> String? {
        guard let session = storedSession, session.isRenewable else { return token }
        flushPendingPersist()
        guard session.needsProactiveRefresh(at: now(), leeway: refreshLeeway) else { return session.accessToken }
        return try await runRefresh()
    }

    /// Forces a single-flight refresh (e.g. after a socket auth disconnect).
    @discardableResult
    func forceRefresh() async throws -> String? {
        guard isRenewableSession else { return token }
        return try await runRefresh()
    }

    /// Stops any in-flight refresh from persisting credentials or notifying listeners after sign-out.
    func invalidateSession() {
        sessionInvalidated = true
        inFlightRefresh?.cancel()
        inFlightRefresh = nil
    }

    private func refreshAfterUnauthorized(failedToken: String) async throws -> String {
        guard let session = storedSession else { throw CancellationError() }
        if session.accessToken != failedToken, !session.needsProactiveRefresh(at: now(), leeway: refreshLeeway) {
            return session.accessToken
        }
        return try await runRefresh()
    }

    /// Single-flight refresh with persisted `request_id` so crashes or dropped connections retry idempotently.
    private func runRefresh() async throws -> String {
        guard !sessionInvalidated else { throw CancellationError() }
        if let existing = inFlightRefresh { return try await existing.value }
        guard var session = storedSession, let refreshToken = session.refreshToken, !refreshToken.isEmpty else {
            return token ?? ""
        }
        // Never rotate again while a previous rotation is still unpersisted in the Keychain.
        guard flushPendingPersist() else {
            throw APIError(status: 0, message: "Couldn't save your session to the Keychain.")
        }
        let requestId = session.pendingRefreshRequestId?.isEmpty == false ? session.pendingRefreshRequestId! : UUID().uuidString.lowercased()
        if session.pendingRefreshRequestId != requestId {
            var pending = session
            pending.pendingRefreshRequestId = requestId
            guard persistSession?(pending) != false else {
                throw APIError(status: 0, message: "Couldn't save your session to the Keychain.")
            }
            session = pending
            storedSession = pending
        }
        let task = Task<String, Error> {
            defer { self.inFlightRefresh = nil }
            var req = URLRequest(url: baseURL.appending(path: "/api/v1/auths/sessions/refresh"))
            req.httpMethod = "POST"
            req.httpShouldHandleCookies = false
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(["refresh_token": refreshToken, "request_id": requestId])
            let (data, response) = try await URLSession.shared.data(for: req)
            guard !self.sessionInvalidated else { throw CancellationError() }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                let error = Self.apiError(status: status, data: data)
                if status == 401 { NotificationCenter.default.post(name: Self.unauthorizedNotification, object: self) }
                throw error
            }
            let updated = try JSONDecoder().decode(SessionCredentials.self, from: data).stored
            self.storedSession = updated
            self.sessionNeedsPersist = (self.persistSession?(updated) == false)
            if self.sessionNeedsPersist {
                print("Linda: couldn't persist the rotated session to the Keychain; will retry")
            }
            self.onTokenUpdate?(updated)
            return updated.accessToken
        }
        inFlightRefresh = task
        return try await task.value
    }

    private static func apiError(status: Int, data: Data) -> APIError {
        var message = HTTPURLResponse.localizedString(forStatusCode: status).capitalized
        if let json = try? JSONDecoder().decode(JSONValue.self, from: data) {
            message = json["detail"]?.string ?? json["detail"]?[0]?["msg"]?.string ?? json["message"]?.string ?? message
        }
        return APIError(status: status, message: message)
    }

    /// Posted (with this client as `object`) when a request that carried a token gets 401: the session expired or was revoked.
    static let unauthorizedNotification = Notification.Name("Linda.unauthorized")

    // MARK: Plumbing

    fileprivate func request(_ method: String, _ path: String, query: [String: String] = [:]) -> URLRequest {
        var components = URLComponents(url: baseURL.appending(path: path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty {
            components.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        var req = URLRequest(url: components.url!)
        req.httpMethod = method
        req.httpShouldHandleCookies = false
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        return req
    }

    /// `reportsUnauthorized` false keeps a 401 from ending the session: Open WebUI also answers 401 when
    /// the account lacks a permission, as the workspace routes do.
    fileprivate func send(_ req: URLRequest, reportsUnauthorized: Bool = true, retriesAuth: Bool = true) async throws -> Data {
        try await sendWithResponse(req, reportsUnauthorized: reportsUnauthorized, retriesAuth: retriesAuth).data
    }

    fileprivate func sendWithResponse(_ req: URLRequest, reportsUnauthorized: Bool = true, retriesAuth: Bool = true) async throws -> (data: Data, response: HTTPURLResponse) {
        var request = req
        request.httpShouldHandleCookies = false
        let usesAuth = request.value(forHTTPHeaderField: "Authorization") != nil
        var sentToken = request.value(forHTTPHeaderField: "Authorization").flatMap { $0.hasPrefix("Bearer ") ? String($0.dropFirst(7)) : nil }
        if usesAuth, retriesAuth, isRenewableSession, let fresh = try await refreshIfNeeded() {
            request.setValue("Bearer \(fresh)", forHTTPHeaderField: "Authorization")
            sentToken = fresh
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 0
        guard (200..<300).contains(status), let http else {
            if status == 401, usesAuth, retriesAuth, isRenewableSession, let sentToken {
                let refreshed = try await refreshAfterUnauthorized(failedToken: sentToken)
                var retried = request
                retried.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
                return try await sendWithResponse(retried, reportsUnauthorized: reportsUnauthorized, retriesAuth: false)
            }
            if status == 401, reportsUnauthorized, usesAuth, await sessionIsRejected() {
                NotificationCenter.default.post(name: Self.unauthorizedNotification, object: self)
            }
            throw Self.apiError(status: status, data: data)
        }
        return (data, http)
    }

    /// Whether the server rejects the session itself. Open WebUI also answers 401 for a route the account
    /// may not use or a chat that's gone (deleting without chat.delete, pinning a deleted chat), so a 401
    /// ends the session only when the session check answers 401 too; no answer keeps it.
    private func sessionIsRejected() async -> Bool {
        do {
            _ = try await send(request("GET", "/api/v1/auths/"), reportsUnauthorized: false, retriesAuth: false)
            return false
        } catch let error as APIError {
            return error.status == 401
        } catch {
            return false
        }
    }

    func get<T: Decodable>(_ path: String, query: [String: String] = [:], as: T.Type = T.self,
                           reportsUnauthorized: Bool = true) async throws -> T {
        try await decode(T.self, from: try await send(request("GET", path, query: query), reportsUnauthorized: reportsUnauthorized))
    }

    @discardableResult
    func post<T: Decodable>(_ path: String, body: JSONValue? = nil, as: T.Type = T.self) async throws -> T {
        try await decode(T.self, from: try await postRaw(path, body: body))
    }

    /// JSONValue responses (most of them, including the largest) are parsed off the main actor. Other types
    /// have main-actor Decodable conformances, so they are decoded here as before.
    private func decode<T: Decodable>(_ type: T.Type, from data: Data) async throws -> T {
        if T.self == JSONValue.self, let value = try await Self.parseJSON(data) as? T { return value }
        return try JSONDecoder().decode(T.self, from: data)
    }

    @concurrent nonisolated static func parseJSON(_ data: Data) async throws -> JSONValue {
        try JSONValue.parse(data)
    }

    private func postRaw(_ path: String, body: JSONValue?) async throws -> Data {
        var req = request("POST", path)
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        return try await send(req)
    }

    func delete(_ path: String) async throws {
        _ = try await send(request("DELETE", path))
    }

    private func multipart(_ path: String, fileURL: URL, fields: [String: String] = [:], query: [String: String] = [:]) async throws -> Data {
        var req = request("POST", path, query: query)
        let boundary = "linda-\(UUID().uuidString)"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = try await Self.multipartBody(fileURL: fileURL, mimeType: Self.mimeType(for: fileURL),
                                                    fields: fields, boundary: boundary)
        req.timeoutInterval = 600
        return try await send(req)
    }

    /// Reads the file and builds the body off the main actor: a large file would otherwise freeze the UI.
    @concurrent nonisolated static func multipartBody(fileURL: URL, mimeType: String, fields: [String: String], boundary: String) async throws -> Data {
        var body = Data()
        for (key, value) in fields {
            body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n")
        }
        let name = fileURL.lastPathComponent.replacingOccurrences(of: "\"", with: "")
        body.append("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\n")
        body.append("Content-Type: \(mimeType)\r\n\r\n")
        body.append(try Data(contentsOf: fileURL))
        body.append("\r\n--\(boundary)--\r\n")
        return body
    }

    static func isImage(_ url: URL) -> Bool {
        ["png", "jpg", "jpeg", "heic", "heif", "gif", "webp", "tiff", "tif", "bmp"].contains(url.pathExtension.lowercased())
    }

    /// A JPEG copy of an HEIC/HEIF photo, as the web app converts one before uploading (models reject
    /// image/heic); nil for any other file, or when it can't be read.
    @concurrent nonisolated static func uploadableImage(_ url: URL) async -> URL? {
        guard ["heic", "heif"].contains(url.pathExtension.lowercased()),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let out = dir.appending(path: url.deletingPathExtension().lastPathComponent + ".jpg")
        if let destination = CGImageDestinationCreateWithURL(out as CFURL, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, CGImageSourceCopyPropertiesAtIndex(source, 0, nil))
            if CGImageDestinationFinalize(destination) { return out }
        }
        try? FileManager.default.removeItem(at: dir)
        return nil
    }

    static func mimeType(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "pdf": "application/pdf"
        case "txt", "md", "log", "csv", "json", "yaml", "yml", "swift", "py": "text/plain"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "heic": "image/heic"
        case "heif": "image/heif"
        case "gif": "image/gif"
        case "webp": "image/webp"
        case "tiff", "tif": "image/tiff"
        case "bmp": "image/bmp"
        case "m4a": "audio/mp4"
        case "wav": "audio/wav"
        case "docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        // Anything else by its system type (mp3, flac, mp4, mov…), as a browser labels a file.
        default: UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        }
    }

    // MARK: Auth & config

    func config() async throws -> ServerConfig { try await get("/api/config") }
    func tools() async throws -> [ToolItem] { try await get("/api/v1/tools/") }
    func machines() async throws -> [Machine] { try await get("/api/v1/machines/") }

    /// Whether a machine answers through Open WebUI's proxy: its working directory, a cheap read every
    /// Open Terminal serves. A 401 here is the machine's, not the session's, so it doesn't sign out.
    func machineReachable(_ id: String) async -> Bool {
        let escaped = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(["/"])) ?? id
        // Escaped here, once: `request` escapes its path again, which would turn "%" into "%25".
        var req = request("GET", "/api/v1/machines")
        req.url = req.url.flatMap { URL(string: $0.absoluteString + "/\(escaped)/files/cwd") }
        req.timeoutInterval = 6
        return (try? await send(req, reportsUnauthorized: false, retriesAuth: false)) != nil
    }

    /// Saves the chat's machine on the server, where Open WebUI's web app keeps it (`chat.machine_id`).
    func setChatMachine(_ chatId: String, machineId: String?) async throws {
        let _: JSONValue = try await post("/api/v1/chats/\(chatId)",
                                          body: ["chat": ["machine_id": machineId.map { .string($0) } ?? .null]])
    }
    /// The person's saved prompts (Workspace › Prompts), for slash commands.
    func prompts() async throws -> [PromptCommand] { PromptCommand.list(from: try await get("/api/v1/prompts/")) }
    /// The person's skills (Workspace › Skills), for `$` mentions, the `/` list and the + menu's Skills.
    func skills() async throws -> [SkillItem] { SkillItem.list(from: try await get("/api/v1/skills/")) }

    // MARK: Workspace (skills and prompts)

    /// A change in Workspace › Skills or Prompts. Open WebUI answers 401 both for a missing permission
    /// (`workspace.skills`, `workspace.prompts`) and for someone else's item, so 401 and 403 become `denied`
    /// instead of ending the session.
    private func workspace(_ method: String, _ path: String, body: JSONValue? = nil, denied: String) async throws -> JSONValue {
        var req = request(method, path)
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONEncoder().encode(body)
        }
        do {
            return try await Self.parseJSON(try await send(req, reportsUnauthorized: false))
        } catch let error as APIError where error.status == 401 || error.status == 403 {
            throw APIError(status: error.status, message: denied)
        }
    }

    /// Every skill the person can see, switched-off ones included (without their instructions).
    func workspaceSkills() async throws -> [WorkspaceSkill] { WorkspaceSkill.list(from: try await get("/api/v1/skills/")) }

    /// One skill with its SKILL.md instructions.
    func workspaceSkill(_ id: String) async throws -> WorkspaceSkill {
        let json = try await workspace("GET", "/api/v1/skills/id/\(id)", denied: "Your account can't open this skill.")
        guard let skill = WorkspaceSkill(json: json) else { throw APIError(status: 0, message: "The server didn't return the skill.") }
        return skill
    }

    func createSkill(_ body: JSONValue) async throws {
        _ = try await workspace("POST", "/api/v1/skills/create", body: body, denied: "Your account can't create skills on this server.")
    }

    func updateSkill(_ id: String, body: JSONValue) async throws {
        _ = try await workspace("POST", "/api/v1/skills/id/\(id)/update", body: body, denied: "Your account can't change this skill.")
    }

    func toggleSkill(_ id: String) async throws {
        _ = try await workspace("POST", "/api/v1/skills/id/\(id)/toggle", denied: "Your account can't change this skill.")
    }

    func deleteSkill(_ id: String) async throws {
        _ = try await workspace("DELETE", "/api/v1/skills/id/\(id)/delete", denied: "Your account can't delete this skill.")
    }

    /// A workspace tool with its source, or nil when the server has none by that id.
    func tool(_ id: String) async throws -> JSONValue? {
        do {
            return try await workspace("GET", "/api/v1/tools/id/\(id)", denied: "Your account can't open this tool.")
        } catch let error as APIError where error.status == 404 || error.status == 400 {
            return nil
        }
    }

    func createTool(_ body: JSONValue) async throws {
        _ = try await workspace("POST", "/api/v1/tools/create", body: body, denied: "Your account can't create tools on this server.")
    }

    func updateTool(_ id: String, body: JSONValue) async throws {
        _ = try await workspace("POST", "/api/v1/tools/id/\(id)/update", body: body, denied: "Your account can't change this tool.")
    }

    /// The person's prompts for Workspace › Prompts, with the server's ids.
    func workspacePrompts() async throws -> [WorkspacePrompt] { WorkspacePrompt.list(from: try await get("/api/v1/prompts/")) }

    func createPrompt(_ body: JSONValue) async throws {
        _ = try await workspace("POST", "/api/v1/prompts/create", body: body, denied: "Your account can't create prompts on this server.")
    }

    /// Open WebUI 0.7 and later address a prompt by id; older servers by its command.
    func updatePrompt(_ prompt: WorkspacePrompt, body: JSONValue) async throws {
        let path = prompt.hasServerID ? "/api/v1/prompts/id/\(prompt.id)/update" : "/api/v1/prompts/command/\(prompt.command)/update"
        _ = try await workspace("POST", path, body: body, denied: "Your account can't change this prompt.")
    }

    func deletePrompt(_ prompt: WorkspacePrompt) async throws {
        let path = prompt.hasServerID ? "/api/v1/prompts/id/\(prompt.id)/delete" : "/api/v1/prompts/command/\(prompt.command)/delete"
        _ = try await workspace("DELETE", path, denied: "Your account can't delete this prompt.")
    }

    /// Signs in with an email and password, or with LDAP (`/auths/ldap`, the directory user name in place
    /// of the email). Open WebUI answers with a session, or with the step that comes before one.
    func signIn(email: String, password: String, ldap: Bool = false) async throws -> SignInStep {
        let answer: JSONValue = ldap
            ? try await post("/api/v1/auths/ldap", body: ["user": .string(email), "password": .string(password)])
            : try await post("/api/v1/auths/signin", body: ["email": .string(email), "password": .string(password)])
        return try SignInStep(answer)
    }

    /// The key and QR code to set an authenticator up with, for an `enroll` challenge.
    func mfaSetup(_ challenge: MFAChallenge) async throws -> String {
        let answer: JSONValue = try await post("/api/v1/auths/mfa/enroll/start", body: ["challenge_token": .string(challenge.token)])
        guard let key = answer["manual_key"]?.string else { throw APIError(status: 0, message: "The server did not return a setup key.") }
        return key
    }

    /// Answers a challenge with a code: the authenticator's (or a recovery code) for `verify` and `enroll`,
    /// the operator's recovery token for `recover` (whose answer is the next challenge). Enrolling also
    /// answers with the recovery codes to keep.
    func mfaAnswer(_ challenge: MFAChallenge, code: String, recovery: Bool = false) async throws -> (step: SignInStep, recoveryCodes: [String]) {
        var body: [String: JSONValue] = ["challenge_token": .string(challenge.token)]
        let path: String
        switch challenge.kind {
        case .recover:
            path = "recover"
            body["reset_token"] = .string(code)
        case .enroll, .verify:
            path = challenge.kind == .enroll ? "enroll/confirm" : "verify"
            body["code"] = .string(code)
            body["recovery"] = .bool(recovery)
        }
        let answer: JSONValue = try await post("/api/v1/auths/mfa/" + path, body: .object(body))
        return (try SignInStep(answer), answer["recovery_codes"]?.array?.compactMap(\.string) ?? [])
    }

    func sessionUser() async throws -> SessionUser { try await get("/api/v1/auths/") }

    private func postUnretried<T: Decodable>(_ path: String, body: [String: String]) async throws -> T {
        var req = request("POST", path)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(body)
        return try JSONDecoder().decode(T.self, from: try await send(req, reportsUnauthorized: false, retriesAuth: false))
    }

    func createNativeSession(name: String) async throws -> SessionCredentials {
        try await postUnretried("/api/v1/auths/sessions", body: ["name": name])
    }

    func createAuthorizationRequest(name: String, redirectURI: String, state: String, codeChallenge: String) async throws -> String {
        let json: JSONValue = try await postUnretried("/api/v1/auths/sessions/requests", body: [
            "name": name, "redirect_uri": redirectURI, "state": state, "code_challenge": codeChallenge
        ])
        guard let id = json["session_id"]?.string, !id.isEmpty else {
            throw APIError(status: 0, message: "The server did not return a login request id.")
        }
        return id
    }

    func exchangeAuthorizationCode(sessionId: String, code: String, codeVerifier: String, redirectURI: String) async throws -> SessionCredentials {
        try await postUnretried("/api/v1/auths/sessions/exchange", body: [
            "session_id": sessionId, "code": code, "code_verifier": codeVerifier, "redirect_uri": redirectURI
        ])
    }

    func signOut() async {
        let refresh = storedSession?.refreshToken
        let primary = (storedSession?.isAccessTokenExpired(at: now()) == true ? refresh : nil) ?? token
        func call(_ method: String, _ bearer: String?) async throws {
            var req = request(method, "/api/v1/auths/signout")
            if let bearer { req.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization") }
            _ = try await send(req, reportsUnauthorized: false, retriesAuth: false)
        }
        do {
            try await call("POST", primary)
        } catch let error as APIError where error.status == 401 {
            if let refresh, primary != refresh { try? await call("POST", refresh) }
        } catch let error as APIError where error.status == 405 {
            try? await call("GET", primary)
        } catch {}
    }

    // MARK: Models

    func models() async throws -> [AIModel] {
        let json: JSONValue = try await get("/api/models")
        let list = json["data"]?.array ?? json.array ?? []
        return list.compactMap(model(from:))
    }

    /// One entry of `/api/models`.
    func model(from item: JSONValue) -> AIModel? {
            guard let id = item["id"]?.string else { return nil }
            #if DEBUG
            if ProcessInfo.processInfo.environment["LINDA_MODELS"] != nil, Self.contextWindow(item) == nil {
                // Field names only, to find where a server puts its context size.
                func keys(_ v: JSONValue?) -> String { (v?.object?.keys.sorted() ?? []).joined(separator: ",") }
                print("LINDA keys \(id): top[\(keys(item))] openai[\(keys(item["openai"]))] meta[\(keys(item["openai"]?["meta"]))] info.params[\(keys(item["info"]?["params"]))] ollama[\(keys(item["ollama"]))]")
            }
            #endif
            return AIModel(
                id: id,
                name: item["name"]?.string ?? id,
                ownedBy: item["owned_by"]?.string,
                description: item["info"]?["meta"]?["description"]?.string,
                filters: (item["filters"]?.array ?? []).compactMap { filter in
                    guard let id = filter["id"]?.string else { return nil }
                    return ModelFilter(id: id, name: filter["name"]?.string ?? id,
                                       description: filter["description"]?.string ?? "",
                                       icon: iconURL(filter["icon"]),
                                       hasUserValves: filter["has_user_valves"]?.bool ?? false)
                },
                filterIds: (item["info"]?["meta"]?["filterIds"]?.array ?? []).compactMap(\.string),
                defaultFilterIds: (item["info"]?["meta"]?["defaultFilterIds"]?.array ?? []).compactMap(\.string),
                actions: (item["actions"]?.array ?? []).compactMap { action in
                    guard let id = action["id"]?.string else { return nil }
                    return ModelAction(id: id, name: action["name"]?.string ?? id,
                                       description: action["description"]?.string ?? "",
                                       icon: iconURL(action["icon"]))
                },
                isPipe: item["pipe"] != nil && item["pipe"]?.isNull != true,
                toolIds: (item["info"]?["meta"]?["toolIds"]?.array ?? []).compactMap(\.string),
                vision: item["info"]?["meta"]?["capabilities"]?["vision"]?.bool ?? true,
                visionExplicit: item["info"]?["meta"]?["capabilities"]?["vision"]?.bool != nil,
                webSearch: item["info"]?["meta"]?["capabilities"]?["web_search"]?.bool ?? true,
                imageGeneration: item["info"]?["meta"]?["capabilities"]?["image_generation"]?.bool ?? true,
                codeInterpreter: item["info"]?["meta"]?["capabilities"]?["code_interpreter"]?.bool ?? true,
                efforts: Effort.sorted((item["reasoning"]?["supported_efforts"]?.array ?? item["openai"]?["reasoning"]?["supported_efforts"]?.array ?? []).compactMap(\.string)),
                contextWindow: Self.contextWindow(item)
            )
    }

    /// A plugin icon: a web URL, a data: URL, or a path on the server.
    func iconURL(_ value: JSONValue?) -> URL? {
        guard let text = value?.string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return URL(string: text, relativeTo: baseURL)?.absoluteURL
    }

    /// The context window from whichever field the model's server or Open WebUI fills: the model's own
    /// num_ctx setting first, then what OpenAI-style servers report (vLLM, llama.cpp, OpenRouter, Ollama).
    static func contextWindow(_ item: JSONValue) -> Int? {
        let candidates: [JSONValue?] = [
            item["info"]?["params"]?["num_ctx"], item["params"]?["num_ctx"],
            item["context_length"], item["context_window"], item["max_model_len"],
            item["openai"]?["context_length"], item["openai"]?["context_window"], item["openai"]?["max_model_len"],
            item["openai"]?["meta"]?["n_ctx"], item["openai"]?["top_provider"]?["context_length"],
            item["openai"]?["meta"]?["n_ctx_train"],
            item["ollama"]?["details"]?["context_length"],
        ]
        return candidates.lazy.compactMap { $0?.int }.first { $0 > 0 }
    }

    // MARK: Chats

    /// Every chat, page by page (the server sends at most 60 a page).
    /// The chat list as Open WebUI's sidebar asks for it. Pinned chats are left out (they have their own
    /// list), and so are chats in folders unless `includeFolders`: they show inside their folders.
    func chats(includeFolders: Bool = false, sortBy: String = "updated_at", status: String = "active") async throws -> [ChatSummary] {
        try await Self.collectPages(pageSize: 60, id: \.id) {
            try await self.get("/api/v1/chats/", query: [
                "page": "\($0)", "include_folders": "\(includeFolders)", "sort_by": sortBy, "status": status
            ])
        }
    }

    /// The newest chats of every kind (in folders and pinned ones included), one page of 60, as Open WebUI's
    /// search lists them before anything is typed.
    func recentChats() async throws -> [ChatSummary] {
        try await get("/api/v1/chats/", query: ["page": "1", "include_folders": "true", "include_pinned": "true"])
    }

    // MARK: Folders

    func folders() async throws -> [ChatFolder] { try await get("/api/v1/folders/") }
    /// A folder's own chats (not its subfolders'), unread first, ten a page.
    /// A folder someone shared with this person lists everyone's chats in it through /folders/{id}/shared/chats, as the
    /// web's SharedFolderItem reads it; the person's own list holds only their own chats.
    func folderChats(_ folderId: String, shared: Bool = false) async throws -> [ChatSummary] {
        try await Self.collectPages(pageSize: 10, id: \.id) { page in
            if shared {
                let answer: SharedFolderChats = try await self.get("/api/v1/folders/\(folderId)/shared/chats", query: ["page": "\(page)"])
                return answer.chats
            }
            return try await self.get("/api/v1/chats/folder/\(folderId)/list", query: ["page": "\(page)"])
        }
    }
    private nonisolated struct SharedFolderChats: Decodable { var chats: [ChatSummary] }
    func createFolder(name: String, parentId: String?) async throws {
        var body: [String: JSONValue] = ["name": .string(name)]
        if let parentId { body["parent_id"] = .string(parentId) }
        let _: JSONValue = try await post("/api/v1/folders/", body: .object(body))
    }
    func renameFolder(_ id: String, name: String) async throws {
        let _: JSONValue = try await post("/api/v1/folders/\(id)/update", body: ["name": .string(name)])
    }
    func setFolderExpanded(_ id: String, _ expanded: Bool) async throws {
        let _: JSONValue = try await post("/api/v1/folders/\(id)/update/expanded", body: ["is_expanded": .bool(expanded)])
    }
    /// Deletes a folder and its subfolders. With `deleteContents` false their chats move out to the chat list.
    func deleteFolder(_ id: String, deleteContents: Bool) async throws {
        _ = try await send(request("DELETE", "/api/v1/folders/\(id)", query: ["delete_contents": "\(deleteContents)"]))
    }
    func markFolderRead(_ id: String) async throws { let _: JSONValue = try await post("/api/v1/folders/\(id)/read") }
    /// Moves a chat into a folder, or out of any folder with nil.
    func moveChat(_ id: String, toFolder folderId: String?) async throws {
        let _: JSONValue = try await post("/api/v1/chats/\(id)/folder", body: ["folder_id": folderId.map { .string($0) } ?? .null])
    }
    /// Sets top-level fields of a chat's stored data; the server keeps the rest.
    func updateChatFields(_ id: String, _ fields: [String: JSONValue]) async throws {
        let _: JSONValue = try await post("/api/v1/chats/\(id)", body: ["chat": .object(fields)])
    }
    func markAllChatsRead() async throws { let _: JSONValue = try await post("/api/v1/chats/read") }
    func markChatUnread(_ id: String) async throws { let _: JSONValue = try await post("/api/v1/chats/\(id)/unread") }
    func pinnedChats() async throws -> [ChatSummary] { try await get("/api/v1/chats/pinned") }
    func archivedChats() async throws -> [ChatSummary] {
        try await Self.collectPages(pageSize: 60, id: \.id) {
            try await self.get("/api/v1/chats/archived", query: ["page": "\($0)"])
        }
    }
    func searchChats(_ text: String) async throws -> [ChatSummary] {
        // 60 a page on the server; every page, so a common word finds every chat.
        try await Self.collectPages(pageSize: 60, id: \.id) {
            try await self.get("/api/v1/chats/search", query: ["text": text, "page": "\($0)"])
        }
    }
    /// Open WebUI answers 401 for a chat that's gone or not this account's ("not found"), so that 401
    /// doesn't end the session: a thread or chat deleted elsewhere while open here only fails to load.
    func chat(_ id: String) async throws -> ChatRecord {
        try ChatRecord(json: try await get("/api/v1/chats/\(id)", reportsUnauthorized: false))
    }

    func renameChat(_ id: String, title: String) async throws {
        let _: JSONValue = try await post("/api/v1/chats/\(id)", body: ["chat": ["title": .string(title)]])
    }
    func resolveToolCall(_ callId: String, message messageId: String, chat id: String, approve: Bool) async throws {
        try await resolveToolCall(callId, message: messageId, chat: id, action: approve ? "approve" : "reject")
    }
    /// Resolves a saved tool call: approve, reject, or answer (an `ask_user` call, with `answers`).
    func resolveToolCall(_ callId: String, message messageId: String, chat id: String, action: String,
                         extra: [String: JSONValue] = [:]) async throws {
        var body: [String: JSONValue] = ["call_id": .string(callId), "action": .string(action)]
        body.merge(extra) { _, new in new }
        let _: JSONValue = try await post("/api/v1/chats/\(id)/messages/\(messageId)/resolve", body: .object(body))
    }
    func deleteMessage(_ messageId: String, inChat id: String) async throws {
        try await delete("/api/v1/chats/\(id)/messages/\(messageId)")
    }
    func togglePin(_ id: String) async throws { let _: JSONValue = try await post("/api/v1/chats/\(id)/pin") }
    func toggleArchive(_ id: String) async throws { let _: JSONValue = try await post("/api/v1/chats/\(id)/archive") }
    /// Every saved model row (workspace models and overrides of connection models). Admins only.
    func modelRows() async throws -> [JSONValue] {
        let json: JSONValue = try await get("/api/v1/models/all")
        return json.array ?? []
    }
    func updateModelRow(_ row: JSONValue) async throws {
        let _: JSONValue = try await post("/api/v1/models/model/update", body: row)
    }
    func createModelRow(_ row: JSONValue) async throws {
        let _: JSONValue = try await post("/api/v1/models/create", body: row)
    }

    /// Saves a new chat from a chat JSON (history, models, title) and returns it.
    func createChat(_ chat: JSONValue) async throws -> ChatRecord {
        try ChatRecord(json: try await post("/api/v1/chats/new", body: ["chat": chat]))
    }
    /// A copy of a chat up to `messageId` (its current message when nil), made by the server.
    func forkChat(_ id: String, at messageId: String?) async throws -> ChatRecord {
        try ChatRecord(json: try await post("/api/v1/chats/\(id)/fork", body: ["message_id": messageId.map(JSONValue.string) ?? .null]))
    }
    func deleteChat(_ id: String) async throws { try await delete("/api/v1/chats/\(id)") }
    /// A chat's threads (`GET /api/v1/chats/{id}/children`): its sub-agents, background commands and timers.
    func chatChildren(_ id: String) async throws -> [ChatChild] { try await get("/api/v1/chats/\(id)/children", reportsUnauthorized: false) }
    func cancelRuns(chatId: String) async throws {
        let _: JSONValue = try await post("/api/v1/chats/\(chatId)/runs/cancel", body: [:])
    }

    /// Runs an Action function on a reply (`POST /api/chat/actions/{id}`). Returns what the action returned.
    func runAction(_ actionId: String, body: JSONValue) async throws -> JSONValue {
        try await post("/api/chat/actions/\(actionId)", body: body)
    }

    /// Replaces a saved message's text, as Open WebUI does with what an action returns.
    /// Saves messages into a chat's history, as the web app's updateChat does: the server merges them by
    /// id with what it has (each one sent replaces the stored copy) and rebuilds the tree from parent ids.
    func saveHistory(_ id: String, messages: [String: JSONValue], currentId: String?) async throws {
        var history: [String: JSONValue] = ["messages": .object(messages)]
        if let currentId { history["currentId"] = .string(currentId) }
        let _: JSONValue = try await post("/api/v1/chats/\(id)", body: ["chat": ["history": .object(history)]])
    }
    /// A rating's feedback for Admin › Evaluations: a new one, or an update of the one saved before.
    func saveFeedback(_ feedback: JSONValue, id: String?) async throws -> JSONValue {
        if let id { return try await post("/api/v1/evaluations/feedback/\(id)", body: feedback) }
        return try await post("/api/v1/evaluations/feedback", body: feedback)
    }
    func updateMessageContent(_ messageId: String, inChat id: String, content: String) async throws {
        let _: JSONValue = try await post("/api/v1/chats/\(id)/messages/\(messageId)", body: ["content": .string(content)])
    }

    // MARK: Valves

    /// A plugin's settings: `collection` is tools or functions; `user` picks the person's own (UserValves).
    func valves(_ collection: String, id: String, user: Bool) async throws -> (spec: JSONValue?, values: JSONValue?) {
        let base = "/api/v1/\(collection)/id/\(id)/valves" + (user ? "/user" : "")
        let spec: JSONValue = try await get(base + "/spec")
        // The server answers null when nothing is saved, so a thrown error is a real failure: saving over
        // values that couldn't be read would erase them.
        let values: JSONValue = try await get(base)
        return (spec.isNull ? nil : spec, values.isNull ? nil : values)
    }

    func updateValves(_ collection: String, id: String, user: Bool, values: JSONValue) async throws -> JSONValue {
        try await post("/api/v1/\(collection)/id/\(id)/valves" + (user ? "/user" : "") + "/update", body: values)
    }

    /// Starts a reply. Open WebUI saves the turn and streams the reply over the socket.
    func startCompletion(_ body: JSONValue) async throws -> JSONValue {
        try await post("/api/chat/completions", body: body)
    }


    // MARK: Knowledge

    func knowledgeBases() async throws -> [KnowledgeBase] {
        // 30 a page on the server; every page, so the picker offers them all.
        try await Self.collectPages(pageSize: 30, id: \.id) {
            try await self.get("/api/v1/knowledge/", query: ["page": "\($0)"], as: ItemsOrArray<KnowledgeBase>.self).items
        }
    }

    // MARK: Files

    /// Images go up with `process=false`, as Open WebUI's own composer does: they're passed to the model
    /// as pictures, and document processing would reject them.
    func upload(_ fileURL: URL) async throws -> UploadedFile {
        let image = Self.isImage(fileURL)
        let data = try await multipart("/api/v1/files/", fileURL: fileURL, query: image ? ["process": "false"] : [:])
        return try JSONDecoder().decode(UploadedFile.self, from: data)
    }
    func file(_ id: String) async throws -> UploadedFile { try await get("/api/v1/files/\(id)") }
    /// Waits until the server has extracted and embedded an uploaded file.
    func waitUntilProcessed(_ id: String) async throws {
        var failures = 0
        for _ in 0..<240 {
            try Task.checkCancellation()
            let status: JSONValue
            do {
                status = try await get("/api/v1/files/\(id)/process/status")
                failures = 0
            } catch {
                // A few dropped polls are tolerated; a run of them is a real failure.
                try Task.checkCancellation()
                failures += 1
                if failures >= 3 { throw error }
                try await Task.sleep(for: .milliseconds(750))
                continue
            }
            switch status["status"]?.string {
            case "completed": return
            case "failed": throw APIError(status: 422, message: status["error"]?.string ?? "Processing failed")
            default: try await Task.sleep(for: .milliseconds(750))
            }
        }
        throw APIError(status: 408, message: "The server is still processing the file. Try again in a moment.")
    }

    /// The session token only goes to the server itself: same scheme, host and port (default ports filled in).
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        func origin(_ url: URL) -> (String, String, Int)? {
            guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
            let port = url.port ?? (scheme == "https" ? 443 : scheme == "http" ? 80 : -1)
            return (scheme, host, port)
        }
        guard let x = origin(a), let y = origin(b) else { return false }
        return x == y
    }

    /// An image a reply links to: a data: URL's bytes, a path or link on this server fetched with the session,
    /// or a link elsewhere fetched without it (the token never leaves this server).
    func markdownImage(_ link: String) async throws -> Data {
        if link.hasPrefix("data:"), let comma = link.firstIndex(of: ",") {
            let header = link[..<comma], payload = String(link[link.index(after: comma)...])
            let data = header.hasSuffix(";base64")
                ? Data(base64Encoded: payload, options: .ignoreUnknownCharacters)
                : payload.removingPercentEncoding?.data(using: .utf8)
            guard let data else { throw APIError(status: 0, message: "Couldn't read the image") }
            return data
        }
        guard let url = URL(string: link, relativeTo: baseURL)?.absoluteURL, let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else { throw APIError(status: 0, message: "Couldn't open the image") }
        var req = URLRequest(url: url)
        req.setValue("image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        if Self.sameOrigin(url, baseURL), let token {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            do { return try await send(req, reportsUnauthorized: false, retriesAuth: true) }
            catch let error as APIError { throw APIError(status: error.status, message: "Couldn't load the image") }
        }
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw APIError(status: (response as? HTTPURLResponse)?.statusCode ?? 0, message: "Couldn't load the image")
        }
        return data
    }

    /// Downloads an uploaded file's bytes, with the file name the server reports.
    func fileContent(_ id: String) async throws -> (data: Data, name: String?, mimeType: String?) {
        var req = request("GET", "/api/v1/files/\(id)/content")
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        let (data, http): (Data, HTTPURLResponse)
        do {
            (data, http) = try await sendWithResponse(req, reportsUnauthorized: true, retriesAuth: true)
        } catch let error as APIError {
            throw APIError(status: error.status, message: "Couldn't open the file")
        }
        var name: String?
        if let disposition = http.value(forHTTPHeaderField: "Content-Disposition") {
            if let r = disposition.range(of: "filename*=UTF-8''") {
                name = String(disposition[r.upperBound...]).components(separatedBy: ";").first?.removingPercentEncoding
            } else if let r = disposition.range(of: "filename=") {
                name = String(disposition[r.upperBound...]).components(separatedBy: ";").first?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            }
        }
        return (data, name, http.mimeType)
    }

    // MARK: Audio

    /// `language` is an ISO code such as "en"; nil lets the server detect it.
    func transcribe(_ fileURL: URL, language: String? = nil) async throws -> String {
        let fields = language.map { ["language": $0] } ?? [:]
        let data = try await multipart("/api/v1/audio/transcriptions", fileURL: fileURL, fields: fields)
        return (try await Self.parseJSON(data))["text"]?.string ?? ""
    }

    func speech(_ text: String, voice: String?) async throws -> Data {
        var body: [String: JSONValue] = ["input": .string(text)]
        if let voice, !voice.isEmpty { body["voice"] = .string(voice) }
        return try await postRaw("/api/v1/audio/speech", body: .object(body))
    }
}

// MARK: Account, memory and data

struct Memory: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var content: String
    var updatedAt: Int
    enum CodingKeys: String, CodingKey { case id, content; case updatedAt = "updated_at" }
}

struct SharedChat: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var title: String
    var shareId: String?
    var updatedAt: Int
    enum CodingKeys: String, CodingKey { case id, title; case shareId = "share_id"; case updatedAt = "updated_at" }
}

struct ServerFile: Decodable, Identifiable, Hashable, Sendable {
    var id: String
    var userId: String
    var filename: String
    var createdAt: Int
    var size: Int?
    enum CodingKeys: String, CodingKey { case id, filename, meta; case userId = "user_id"; case createdAt = "created_at" }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        userId = try c.decode(String.self, forKey: .userId)
        filename = try c.decode(String.self, forKey: .filename)
        createdAt = try c.decode(Int.self, forKey: .createdAt)
        size = (try? c.decode(JSONValue.self, forKey: .meta))?["size"]?.int
    }
}

extension APIClient {
    /// The signed-in person with their profile (bio, gender, birth date, picture).
    func profile() async throws -> JSONValue { try await get("/api/v1/auths/") }

    func updateProfile(_ fields: JSONValue) async throws {
        let _: JSONValue = try await post("/api/v1/auths/update/profile", body: fields)
    }

    func updatePassword(current: String, new: String) async throws {
        let _: JSONValue = try await post("/api/v1/auths/update/password",
                                          body: ["password": .string(current), "new_password": .string(new)])
    }

    /// The API key's hint (it isn't shown again after it's made), or nil when there's none.
    func apiKeyHint() async throws -> String? {
        do { return (try await get("/api/v1/auths/api_key") as JSONValue)["api_key"]?.string }
        catch let error as APIError where error.status == 404 { return nil }
    }
    func createAPIKey() async throws -> String {
        let result: JSONValue = try await post("/api/v1/auths/api_key")
        guard let key = result["api_key"]?.string else { throw APIError(status: 0, message: "The server didn't return a key.") }
        return key
    }
    func deleteAPIKey() async throws { try await delete("/api/v1/auths/api_key") }

    func memories() async throws -> [Memory] { try await get("/api/v1/memories/") }
    func addMemory(_ content: String) async throws {
        let _: JSONValue = try await post("/api/v1/memories/add", body: ["content": .string(content), "type": "user"])
    }
    func updateMemory(_ id: String, content: String) async throws {
        let _: JSONValue = try await post("/api/v1/memories/\(id)/update", body: ["content": .string(content)])
    }
    func deleteMemory(_ id: String) async throws { try await delete("/api/v1/memories/\(id)") }
    func deleteAllMemories() async throws { try await delete("/api/v1/memories/delete/user") }

    /// Voices the server's text-to-speech offers.
    func voices() async throws -> [(id: String, name: String)] {
        let result: JSONValue = try await get("/api/v1/audio/voices")
        return (result["voices"]?.array ?? []).compactMap { v in
            guard let id = v["id"]?.string else { return nil }
            return (id, v["name"]?.string ?? id)
        }
    }

    /// Every chat with its messages, as Open WebUI's Export Chats writes them.
    func exportChats() async throws -> Data {
        try await Self.normalizedChatExportOffMain(try await send(request("GET", "/api/v1/chats/all")))
    }
    @concurrent nonisolated private static func normalizedChatExportOffMain(_ data: Data) async throws -> Data {
        try normalizedChatExport(data)
    }

    /// A chat export as a JSON array. Current servers stream NDJSON (one chat per line); older ones send an array.
    nonisolated static func normalizedChatExport(_ data: Data) throws -> Data {
        if let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]), json is [Any] {
            return data
        }
        var items: [Any] = []
        for line in data.split(separator: UInt8(ascii: "\n")) {
            let trimmed = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let item = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [.fragmentsAllowed]) else {
                throw APIError(status: 0, message: "That file isn't an Open WebUI chat export.")
            }
            if let list = item as? [Any] { items += list } else { items.append(item) }
        }
        return try JSONSerialization.data(withJSONObject: items)
    }
    func importChats(_ chats: [JSONValue]) async throws {
        let _: JSONValue = try await post("/api/v1/chats/import", body: ["chats": .array(chats)])
    }
    func archiveAllChats() async throws { let _: JSONValue = try await post("/api/v1/chats/archive/all") }
    func unarchiveAllChats() async throws { let _: JSONValue = try await post("/api/v1/chats/unarchive/all") }
    func deleteAllChats() async throws { try await delete("/api/v1/chats/") }

    func sharedChats() async throws -> [SharedChat] {
        try await Self.collectPages(pageSize: 60, id: \.id) {
            try await self.get("/api/v1/chats/shared", query: ["page": "\($0)"])
        }
    }
    func unshareChat(_ id: String) async throws { try await delete("/api/v1/chats/\(id)/share") }

    /// Every file, page by page. The page size depends on the server, so this stops at an empty page or one with nothing new.
    func files() async throws -> [ServerFile] {
        try await Self.collectPages(pageSize: nil, id: \.id) { try await self.files(page: $0) }
    }
    func files(page: Int) async throws -> [ServerFile] {
        try await get("/api/v1/files/", query: ["page": String(page), "content": "false"], as: ItemsOrArray<ServerFile>.self).items
    }

    /// Reads pages 1, 2, … until one is empty, shorter than `pageSize`, or adds nothing new (a server that
    /// ignores `page` sends the same list again), and never more than `maxPages`. Items are kept once, by id.
    static func collectPages<T: Sendable, ID: Hashable>(
        pageSize: Int?, maxPages: Int = 1000, id: (T) -> ID, fetch: (Int) async throws -> [T]
    ) async throws -> [T] {
        var all: [T] = []
        var seen = Set<ID>()
        for page in 1...maxPages {
            let items = try await fetch(page)
            var added = 0
            for item in items where seen.insert(id(item)).inserted {
                all.append(item)
                added += 1
            }
            if items.isEmpty || added == 0 { break }
            if let pageSize, items.count < pageSize { break }
        }
        return all
    }
    func deleteFile(_ id: String) async throws { try await delete("/api/v1/files/\(id)") }
}

private extension Data {
    nonisolated mutating func append(_ string: String) { append(Data(string.utf8)) }
}

extension ChatRecord {
    /// A chat parsed as JSONValue (off the main actor), read with the same rules as its Decodable conformance.
    init(json: JSONValue) throws {
        func fail(_ key: String) -> DecodingError {
            .dataCorrupted(.init(codingPath: [], debugDescription: "Chat field \(key) is missing or has the wrong type."))
        }
        func optional<V>(_ key: String, _ read: (JSONValue) -> V?) throws -> V? {
            guard let value = json[key], !value.isNull else { return nil }
            guard let read = read(value) else { throw fail(key) }
            return read
        }
        guard json.object != nil else { throw fail("chat") }
        guard let id = json["id"]?.stringValue else { throw fail("id") }
        guard let title = json["title"]?.stringValue else { throw fail("title") }
        guard let chat = json["chat"] else { throw fail("chat") }
        guard let archived = json["archived"]?.bool else { throw fail("archived") }
        let pinned = try optional("pinned") { $0.bool }
        let runIds = try optional("run_ids") { value -> [String]? in
            guard let list = value.array else { return nil }
            let strings = list.compactMap(\.stringValue)
            return strings.count == list.count ? strings : nil
        }
        let sequences = json["stream_sequences"]?.object?.compactMapValues(\.int)
        self.init(id: id, title: title, chat: chat, pinned: pinned, archived: archived, runIds: runIds,
                  streamSequences: sequences?.isEmpty == false ? sequences : nil)
    }
}

private extension JSONValue {
    /// Only a JSON string (`string` also renders numbers).
    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
}

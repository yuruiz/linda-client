import CryptoKit
import Foundation
import Security
#if canImport(UIKit)
import UIKit
#endif

/// Credentials returned by Open WebUI v0.14.2+ native session routes (`/sessions`, `/exchange`, `/refresh`).
struct SessionCredentials: Decodable, Equatable, Sendable {
    var sessionId: String
    var token: String
    var tokenType: String?
    var expiresAt: TimeInterval
    var refreshToken: String
    var refreshExpiresAt: TimeInterval

    enum CodingKeys: String, CodingKey {
        case token
        case sessionId = "session_id"
        case tokenType = "token_type"
        case expiresAt = "expires_at"
        case refreshToken = "refresh_token"
        case refreshExpiresAt = "refresh_expires_at"
    }

    var stored: StoredSession {
        StoredSession(sessionId: sessionId, accessToken: token, accessExpiresAt: expiresAt,
                      refreshToken: refreshToken, refreshExpiresAt: refreshExpiresAt)
    }
}

/// Device-local renewable session persisted in the Keychain (`sync: false`) so devices never share a rotating refresh token.
struct StoredSession: Codable, Equatable, Sendable {
    var sessionId: String?
    var accessToken: String
    var accessExpiresAt: TimeInterval?
    var refreshToken: String?
    var refreshExpiresAt: TimeInterval?
    /// Persisted before `POST /sessions/refresh` and cleared after saving the rotated credentials, so a crash or
    /// dropped connection retries with the same `request_id` (hitting Open WebUI's `matches_retry`) instead of revoking.
    var pendingRefreshRequestId: String?

    var isRenewable: Bool { refreshToken?.isEmpty == false }

    func needsProactiveRefresh(at now: Date, leeway: TimeInterval) -> Bool {
        guard isRenewable, let accessExpiresAt else { return false }
        return now.timeIntervalSince1970 + leeway >= accessExpiresAt
    }

    func isAccessTokenExpired(at now: Date) -> Bool {
        accessExpiresAt.map { now.timeIntervalSince1970 >= $0 } ?? false
    }
}

/// Device-local (`sync: false`) Keychain storage for renewable native sessions, separate from legacy synced tokens.
enum SessionStore {
    static func localAccount(for url: URL) -> String { "session." + url.absoluteString }

    @discardableResult
    static func saveLocal(_ session: StoredSession, for url: URL) -> Bool {
        guard let data = try? JSONEncoder().encode(session),
              let encoded = String(data: data, encoding: .utf8) else { return false }
        return Keychain.save(encoded, account: localAccount(for: url), sync: false)
    }

    static func loadLocal(for url: URL) -> StoredSession? {
        guard let raw = Keychain.load(account: localAccount(for: url), sync: false),
              let data = raw.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(StoredSession.self, from: data)
    }

    static func deleteLocal(for url: URL) { Keychain.delete(account: localAccount(for: url), sync: false) }

    /// Client name for Open WebUI's Sessions list (1...100 chars).
    static func deviceName() -> String {
        #if os(macOS)
        let host = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        #elseif canImport(UIKit)
        let host: String? = UIDevice.current.name.trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        let host: String? = nil
        #endif
        let name = host.flatMap { $0.isEmpty ? nil : "Linda (\($0))" } ?? "Linda"
        return String(name.prefix(100))
    }
}

/// Pending PKCE device authorization request for SSO on Open WebUI v0.14.2+.
struct PKCEAuthRequest: Equatable, Sendable {
    var sessionId: String
    var codeVerifier: String
    var state: String
    var redirectURI: String

    func authorizeURL(server: URL, providerId: String) -> URL {
        var components = URLComponents(url: server.appending(path: "/auth/sessions/\(sessionId)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "provider", value: providerId)]
        return components.url!
    }
}

enum PKCE {
    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static func randomToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return base64URL(Data(bytes))
    }

    static func challenge(for verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }

    static func generateParameters() -> (verifier: String, challenge: String, state: String, redirectURI: String) {
        let verifier = randomToken()
        return (verifier, challenge(for: verifier), randomToken(), "http://127.0.0.1:\(Int.random(in: 49152...65535))/linda/callback")
    }

    /// Returns the one-time `code` if `url` matches `expectedRedirectURI` and `expectedState`; nil for other URLs.
    static func parseCallback(_ url: URL, expectedRedirectURI: String, expectedState: String) throws -> String? {
        guard let expected = URLComponents(string: expectedRedirectURI),
              let actual = URLComponents(url: url, resolvingAgainstBaseURL: false),
              actual.scheme?.lowercased() == expected.scheme?.lowercased(),
              actual.host?.lowercased() == expected.host?.lowercased(),
              actual.port == expected.port, actual.path == expected.path else { return nil }
        let items = actual.queryItems ?? []
        guard items.first(where: { $0.name == "state" })?.value == expectedState,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw APIError(status: 401, message: "Sign-in callback verification failed.")
        }
        return code
    }
}

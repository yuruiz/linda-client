import Foundation
import Testing
@testable import Linda

/// Launch and expiry decisions for the saved session.
struct SessionTests {
    @Test func onlyA401AtLaunchEndsTheSession() {
        #expect(AppModel.launchFailure(status: 401) == (.signedOut, true))
        // A proxy in front of the server can answer 403: keep the token and retry later.
        #expect(AppModel.launchFailure(status: 403) == (.offline, false))
        #expect(AppModel.launchFailure(status: 500) == (.offline, false))
        // No status: no network, a timeout, a bad response.
        #expect(AppModel.launchFailure(status: nil) == (.offline, false))
    }

    @Test func a401EndsOnlyTheCurrentSession() {
        let current = APIClient(baseURL: URL(string: "https://a.example")!, token: "t")
        let old = APIClient(baseURL: URL(string: "https://a.example")!, token: "old")
        let id = ObjectIdentifier(current)
        #expect(AppModel.unauthorizedEndsSession(sender: id, current: id, phase: .signedIn))
        #expect(!AppModel.unauthorizedEndsSession(sender: ObjectIdentifier(old), current: id, phase: .signedIn))
        #expect(!AppModel.unauthorizedEndsSession(sender: nil, current: id, phase: .signedIn))
        #expect(!AppModel.unauthorizedEndsSession(sender: id, current: nil, phase: .signedIn))
        #expect(!AppModel.unauthorizedEndsSession(sender: id, current: id, phase: .signedOut))
        #expect(!AppModel.unauthorizedEndsSession(sender: id, current: id, phase: .offline))
    }

    @Test func rejectedSessionIsDeletedButANewerOneFromAnotherDeviceStays() {
        #expect(!AppModel.storedSessionIsNewer(rejected: "a", stored: "a"))
        #expect(!AppModel.storedSessionIsNewer(rejected: "a", stored: nil))
        #expect(AppModel.storedSessionIsNewer(rejected: "a", stored: "b"))
        #expect(AppModel.storedSessionIsNewer(rejected: nil, stored: "b"))
    }

    @Test func sessionUpgradeDegradesOnlyForUnsupportedServerResponses() {
        #expect(AppModel.sessionUpgradeShouldDegrade(status: 403))
        #expect(AppModel.sessionUpgradeShouldDegrade(status: 404))
        #expect(AppModel.sessionUpgradeShouldDegrade(status: 405))
        #expect(AppModel.sessionUpgradeShouldDegrade(status: 501))
        #expect(!AppModel.sessionUpgradeShouldDegrade(status: 401))
        #expect(!AppModel.sessionUpgradeShouldDegrade(status: 500))
        #expect(!AppModel.sessionUpgradeShouldDegrade(status: nil))
    }

    @Test func proactiveRefreshTriggersInsideLeewayAndNeverWithoutRefreshToken() {
        let renewable = StoredSession(
            sessionId: "sid",
            accessToken: "acc",
            accessExpiresAt: 1000,
            refreshToken: "ref",
            refreshExpiresAt: 9000,
            pendingRefreshRequestId: nil
        )
        #expect(!renewable.needsProactiveRefresh(at: Date(timeIntervalSince1970: 939), leeway: 60))
        #expect(renewable.needsProactiveRefresh(at: Date(timeIntervalSince1970: 940), leeway: 60))
        #expect(renewable.needsProactiveRefresh(at: Date(timeIntervalSince1970: 1500), leeway: 60))

        let nonRenewable = StoredSession(
            sessionId: nil,
            accessToken: "acc",
            accessExpiresAt: 1000,
            refreshToken: nil,
            refreshExpiresAt: nil,
            pendingRefreshRequestId: nil
        )
        #expect(!nonRenewable.needsProactiveRefresh(at: Date(timeIntervalSince1970: 1500), leeway: 60))
    }

    @Test func pkceGeneratesValidChallengeAndVerifiesCallbackState() throws {
        let params = PKCE.generateParameters()
        #expect(params.verifier.count == 43)
        #expect(params.challenge.count == 43)
        #expect(params.state.count >= 32)
        #expect(params.redirectURI.hasPrefix("http://127.0.0.1:"))
        // Known RFC 7636 S256 test vector.
        #expect(PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")

        let good = URL(string: "\(params.redirectURI)?code=abc.def.ghi&state=\(params.state)")!
        #expect(try PKCE.parseCallback(good, expectedRedirectURI: params.redirectURI, expectedState: params.state) == "abc.def.ghi")

        // Unrelated URLs are ignored (nil).
        let other = URL(string: "https://chat.example.test/auth/sessions/123")!
        #expect(try PKCE.parseCallback(other, expectedRedirectURI: params.redirectURI, expectedState: params.state) == nil)

        // Mismatched state on the callback URL throws 401.
        let badState = URL(string: "\(params.redirectURI)?code=abc&state=wrong")!
        #expect(throws: APIError.self) {
            try PKCE.parseCallback(badState, expectedRedirectURI: params.redirectURI, expectedState: params.state)
        }
    }
}

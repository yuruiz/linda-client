import Foundation
import Testing
@testable import Linda

/// Keychain items Linda keeps, removed by prefix (1Password's looked-up secrets when the vault is disconnected).
@Suite(.serialized) struct KeychainTests {
    @Test func itemsWithAPrefixAreDeletedAndOthersKept() {
        let prefix = "linda-tests-\(UUID().uuidString):"
        let other = "linda-tests-other-\(UUID().uuidString)"
        // Also clears what an earlier, failed run left.
        defer { Keychain.deleteAll(prefix: "linda-tests-") }
        // Local items only: nothing from the tests reaches iCloud Keychain.
        #expect(Keychain.save("a", account: prefix + "op://V/A/password", sync: false))
        #expect(Keychain.save("b", account: prefix + "op://V/B/password", sync: false))
        #expect(Keychain.save("c", account: other, sync: false))
        Keychain.deleteAll(prefix: prefix)
        #expect(Keychain.load(account: prefix + "op://V/A/password") == nil)
        #expect(Keychain.load(account: prefix + "op://V/B/password") == nil)
        #expect(Keychain.load(account: other) == "c")
    }

    @Test func renewableSessionIsStoredLocallyAndNeverSynced() {
        let url = URL(string: "https://linda-tests-\(UUID().uuidString).example.test")!
        defer { SessionStore.deleteLocal(for: url) }
        let initial = StoredSession(
            sessionId: "sid-1",
            accessToken: "acc-1",
            accessExpiresAt: 1_800_000_000,
            refreshToken: "ref-1",
            refreshExpiresAt: 1_807_000_000,
            pendingRefreshRequestId: "11111111-1111-1111-1111-111111111111"
        )
        #expect(SessionStore.saveLocal(initial, for: url))
        let acct = SessionStore.localAccount(for: url)
        #expect(!Keychain.isSynced(account: acct))
        #expect(Keychain.load(account: acct, sync: true) == nil)
        #expect(SessionStore.loadLocal(for: url) == initial)

        // Deleting synced scope does not remove the device-local item.
        Keychain.delete(account: acct, sync: true)
        #expect(SessionStore.loadLocal(for: url) == initial)

        // Updating in place keeps the item device-local and preserves the rotated payload.
        var rotated = initial
        rotated.accessToken = "acc-2"
        rotated.refreshToken = "ref-2"
        rotated.pendingRefreshRequestId = nil
        #expect(SessionStore.saveLocal(rotated, for: url))
        #expect(!Keychain.isSynced(account: SessionStore.localAccount(for: url)))
        #expect(SessionStore.loadLocal(for: url) == rotated)

        SessionStore.deleteLocal(for: url)
        #expect(SessionStore.loadLocal(for: url) == nil)
    }
}

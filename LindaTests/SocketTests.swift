import Foundation
import Testing
@testable import Linda

/// Waiting for the socket never hangs: it returns at once when not connecting, and after the timeout
/// when the server can't be reached.
struct SocketTests {
    @Test func waitReturnsAtOnceBeforeConnect() async {
        let socket = SocketClient()
        let start = ContinuousClock.now
        await socket.waitUntilConnected(timeout: .milliseconds(200))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(socket.sessionId == nil)
    }

    @Test func waitTimesOutWhenTheServerIsUnreachable() async {
        let socket = SocketClient()
        socket.connect(baseURL: URL(string: "http://127.0.0.1:9")!, token: "x")
        let start = ContinuousClock.now
        await socket.waitUntilConnected(timeout: .milliseconds(200))
        #expect(ContinuousClock.now - start < .seconds(2))
        #expect(socket.sessionId == nil)
        socket.disconnect()
    }

    /// The server drops the session (Socket.IO "41") on a role or password change: Linda reconnects at once, as
    /// the web does on "io server disconnect", instead of keeping a session id that no event reaches.
    @Test func aServerDisconnectIsNoticed() async {
        let socket = SocketClient()
        socket.connect(baseURL: URL(string: "http://127.0.0.1:9")!, token: "x")
        socket.handle(#"40{"sid":"s1"}"#)
        #expect(socket.sessionId == "s1")
        socket.handle("41")
        #expect(socket.sessionId == nil)
        #expect(!socket.isConnected)
        socket.disconnect()
    }

    @Test func waitReturnsOnDisconnect() async {
        let socket = SocketClient()
        socket.connect(baseURL: URL(string: "http://127.0.0.1:9")!, token: "x")
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            socket.disconnect()
        }
        let start = ContinuousClock.now
        await socket.waitUntilConnected(timeout: .seconds(30))
        #expect(ContinuousClock.now - start < .seconds(5))
    }

    @Test func updatingTokenWhileConnectedReauthenticatesSocketInPlace() {
        let socket = SocketClient()
        var sent: [String] = []
        socket.onOutgoingPacket = { sent.append($0) }
        socket.connect(baseURL: URL(string: "http://127.0.0.1:9")!, token: "tok-1")
        socket.handle(#"40{"sid":"s1"}"#)
        sent.removeAll()

        socket.updateToken("tok-2")
        #expect(socket.currentToken == "tok-2")
        #expect(sent.count == 1)
        #expect(sent[0].hasPrefix(#"42["user-join""#))
        #expect(sent[0].contains(#""token":"tok-2""#))

        // Handshake on a subsequent Engine.IO open uses the updated token.
        sent.removeAll()
        socket.handle(#"0{"pingInterval":25000,"pingTimeout":20000}"#)
        #expect(sent.contains(#"40{"token":"tok-2"}"#))
        socket.disconnect()
    }

    @Test func authFailureRefreshesTokenBeforeReconnecting() async {
        let socket = SocketClient()
        var sent: [String] = []
        socket.onOutgoingPacket = { sent.append($0) }
        var refreshCalled = false
        socket.onAuthFailure = {
            refreshCalled = true
            return "tok-fresh"
        }
        socket.connect(baseURL: URL(string: "http://127.0.0.1:9")!, token: "tok-stale")
        socket.handle(#"40{"sid":"s1"}"#)
        socket.handle("41")

        for _ in 0..<50 where socket.currentToken != "tok-fresh" {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(refreshCalled)
        #expect(socket.currentToken == "tok-fresh")

        sent.removeAll()
        socket.handle(#"0{"pingInterval":25000,"pingTimeout":20000}"#)
        #expect(sent.contains(#"40{"token":"tok-fresh"}"#))
        socket.disconnect()
    }

    @Test func connectError44RefreshesAndBacksOffWithoutDeadSocketOrTightLoop() async {
        let socket = SocketClient()
        var refreshCalls = 0
        socket.onAuthFailure = {
            refreshCalls += 1
            return refreshCalls == 1 ? "tok-2" : nil
        }
        socket.connect(baseURL: URL(string: "http://127.0.0.1:9")!, token: "tok-1")
        // Reset attempt counter right before injecting 44 so a fast localhost ECONNREFUSED can't pre-increment it.
        socket.handle(#"40{"sid":"s1"}"#)
        // First 44 triggers immediate refresh (reconnectAttempt == 1) and updates token.
        socket.handle(#"44{"message":"expired"}"#)
        for _ in 0..<50 where socket.currentToken != "tok-2" {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(refreshCalls == 1 && socket.currentToken == "tok-2")

        // Second 44 without an intervening 40 backs off (does not spin at zero delay or die).
        socket.handle(#"44{"message":"still rejected"}"#)
        #expect(socket.hasScheduledReconnect && socket.currentReconnectAttempt >= 2)
        try? await Task.sleep(for: .milliseconds(40))
        #expect(refreshCalls == 1)

        // Transient refresh failure (nil) on first 44 after a connect schedules backoff instead of leaving socket dead.
        socket.handle(#"40{"sid":"s2"}"#)
        #expect(socket.currentReconnectAttempt == 0)
        socket.handle(#"44{"message":"transient"}"#)
        for _ in 0..<50 where refreshCalls < 2 {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(refreshCalls == 2 && socket.hasScheduledReconnect && socket.currentReconnectAttempt >= 2)
        socket.disconnect()
    }
}

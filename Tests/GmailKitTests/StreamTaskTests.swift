import Foundation
import Network
import Testing

@testable import GmailKit

/// Covers stream timeouts, dropped connecting sockets, concurrent opens (which used to trigger a
/// CFNetwork heap-corruption crash on macOS 12), task cancellation, full-duplex I/O, and refused ports.
@Suite struct StreamTaskTests {
    @Test func imapGreetingTimesOutThenTheServerHangsUp() async throws {
        let server = try await StallingServer(hangUpAfter: 1.5)
        var kept: [IMAPConnection] = []
        for i in 0..<6 {
            let connection = IMAPConnection(host: "127.0.0.1", port: server.port)
            try await connection.open()
            await #expect(throws: GmailIMAP.IMAPError.self) { try await connection.readResponse(timeout: 0.3) }
            if i.isMultiple(of: 2) { kept.append(connection) }  // the others are dropped while connecting
        }
        try await Task.sleep(nanoseconds: 2_500_000_000)  // past the hang-up
        #expect(kept.count == 3)
    }

    @Test func smtpGreetingTimesOutThenTheServerHangsUp() async throws {
        let server = try await StallingServer(hangUpAfter: 1.5)
        var kept: [SMTPConnection] = []
        for i in 0..<6 {
            let connection = SMTPConnection(host: "127.0.0.1", port: server.port, timeout: 0.3)
            connection.open()
            await #expect(throws: GmailSMTP.SMTPError.self) { _ = try await connection.reply() }
            if i.isMultiple(of: 2) { kept.append(connection) }
        }
        try await Task.sleep(nanoseconds: 2_500_000_000)
        #expect(kept.count == 3)
    }

    /// Reproduces the `GmailAccountSync.connectIMAP` concurrent burst that crashed CFNetwork on macOS 12.
    @Test func concurrentIMAPOpensAndTimeouts() async throws {
        let server = try await StallingServer(hangUpAfter: 1.0)
        let kept = await withTaskGroup(of: IMAPConnection?.self) { group in
            for i in 0..<16 {
                group.addTask {
                    let connection = IMAPConnection(host: "127.0.0.1", port: server.port)
                    try? await connection.open()
                    do {
                        _ = try await connection.readResponse(timeout: 0.25)
                    } catch is GmailIMAP.IMAPError {
                        // expected
                    } catch {
                        Issue.record("Unexpected error: \(error)")
                    }
                    return i.isMultiple(of: 2) ? connection : nil
                }
            }
            var result: [IMAPConnection] = []
            for await item in group {
                if let item { result.append(item) }
            }
            return result
        }
        try await Task.sleep(nanoseconds: 1_500_000_000)  // past the hang-up
        #expect(kept.count == 8)
    }

    @Test func cancelledReadWakesImmediately() async throws {
        let server = try await StallingServer(hangUpAfter: 5.0)
        let connection = IMAPConnection(host: "127.0.0.1", port: server.port)
        try await connection.open()

        let start = Date()
        let task = Task {
            try await connection.readResponse(timeout: 60)
        }
        try await Task.sleep(nanoseconds: 80_000_000)
        task.cancel()

        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
        #expect(Date().timeIntervalSince(start) < 2.0)
    }

    /// Full-duplex concurrent read + write (the IMAP IDLE + DONE pattern) and clean EOF handling.
    @Test func concurrentReadAndWriteAndEOF() async throws {
        let server = try await ReplyAndCloseServer()
        let stream = TLSStream(host: "127.0.0.1", port: server.port, parameters: .tcp)
        stream.open()
        defer { stream.close() }

        // Start a read while the server is still waiting for our command (like IMAP IDLE).
        let reader = Task {
            try await stream.readOnce(minLength: 1, maxLength: 4096, timeout: 5)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        try await stream.writeOnce(Data("DONE\r\n".utf8), timeout: 5)

        let (data, atEnd) = try await reader.value
        #expect(data == Data("OK DONE\r\n".utf8))
        // After the server closes, a follow-up read reports EOF cleanly without hanging.
        if !atEnd {
            let (tail, eof) = try await stream.readOnce(minLength: 1, maxLength: 4096, timeout: 5)
            #expect(tail == nil || tail!.isEmpty)
            #expect(eof)
        } else {
            let (tail, eof) = try await stream.readOnce(minLength: 1, maxLength: 4096, timeout: 5)
            #expect(tail == nil)
            #expect(eof)
        }
    }

    /// Connecting to a closed port should fail promptly via `.waiting(error)`, not wait for the full read timeout.
    @Test func connectionRefusedFailsImmediately() async throws {
        // Bind and immediately close a listener to obtain an unused ephemeral port.
        let unusedPort: Int = try await {
            let server = try await StallingServer(hangUpAfter: 0.1)
            return server.port
        }()
        let connection = IMAPConnection(host: "127.0.0.1", port: unusedPort)
        try await connection.open()

        let start = Date()
        await #expect(throws: GmailIMAP.IMAPError.self) {
            _ = try await connection.readResponse(timeout: 30)
        }
        #expect(Date().timeIntervalSince(start) < 5.0)
    }
}

/// Takes TCP connections on localhost, never answers (so TLS never finishes), and hangs up after a while.
private final class StallingServer: @unchecked Sendable {
    private let listener: NWListener
    let port: Int

    init(hangUpAfter delay: Double) async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let queue = DispatchQueue(label: "StallingServer")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + delay) { connection.cancel() }  // holds it till then
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let resumed = Resumed()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if resumed.first() { continuation.resume(returning: Int(listener.port!.rawValue)) }
                case .failed(let error): if resumed.first() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    deinit { listener.cancel() }
}

/// Waits for a client command, sends a single reply with FIN (EOF), and closes.
private final class ReplyAndCloseServer: @unchecked Sendable {
    private let listener: NWListener
    let port: Int

    init() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        self.listener = listener
        let queue = DispatchQueue(label: "ReplyAndCloseServer")
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { content, _, _, _ in
                guard content != nil else {
                    connection.cancel()
                    return
                }
                connection.send(content: Data("OK DONE\r\n".utf8), isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
            }
        }
        port = try await withCheckedThrowingContinuation { continuation in
            let resumed = Resumed()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: if resumed.first() { continuation.resume(returning: Int(listener.port!.rawValue)) }
                case .failed(let error): if resumed.first() { continuation.resume(throwing: error) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    deinit { listener.cancel() }
}

private final class Resumed: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func first() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

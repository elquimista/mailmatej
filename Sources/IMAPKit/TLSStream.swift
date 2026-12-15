import Foundation
import Network

/// A TLS (or plain TCP for tests) byte stream backed by `Network.framework` (`NWConnection`),
/// shared by IMAP and SMTP.
///
/// Replaces `URLSessionStreamTask`, which is deprecated and has multiple CFNetwork bugs on macOS
/// (double-resuming timed-out read handlers on hang-up, use-after-free on dropped connecting tasks,
/// and unsynchronized `NSMutableArray` mutation / heap corruption under concurrent opens on macOS 12).
public final class TLSStream: @unchecked Sendable {
    public enum StreamError: Error, Sendable {
        case closed
        case timedOut
        case invalidPort
    }

    private let connection: NWConnection?
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var started = false
    private var closed = false
    private var receivedEOF = false
    private var terminalError: Error?
    private var nextWaiterID: UInt64 = 0
    private var waiters: [UInt64: @Sendable (Error) -> Void] = [:]

    public init(host: String, port: Int, parameters: NWParameters = .tls) {
        self.queue = DispatchQueue(label: "MailMateJ.TLSStream")
        if let rawPort = UInt16(exactly: port), let nwPort = NWEndpoint.Port(rawValue: rawPort) {
            self.connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        } else {
            self.connection = nil
        }
    }

    deinit {
        close()
    }

    public func open() {
        lock.withLock {
            guard !started, !closed else { return }
            started = true
            guard let conn = connection else {
                if terminalError == nil { terminalError = StreamError.invalidPort }
                closed = true
                return
            }
            conn.stateUpdateHandler = { [weak self] state in
                switch state {
                case .waiting(let error), .failed(let error):
                    self?.fail(error)
                case .cancelled:
                    self?.fail(StreamError.closed)
                default:
                    break
                }
            }
            conn.start(queue: queue)
        }
    }

    public func close() {
        fail(StreamError.closed)
    }

    private struct ReadResult: Sendable {
        let data: Data?
        let atEnd: Bool
    }

    public func readOnce(minLength: Int, maxLength: Int, timeout: TimeInterval) async throws -> (data: Data?, atEnd: Bool) {
        let alreadyEOF: Bool = lock.withLock { receivedEOF && terminalError == nil && !closed }
        if alreadyEOF { return (nil, true) }

        let result: ReadResult = try await runOperation(timeout: timeout) { connection, op in
            connection.receive(minimumIncompleteLength: max(1, minLength), maximumLength: max(1, maxLength)) { [weak self] content, _, isComplete, error in
                if isComplete {
                    self?.markEOF()
                }
                if let content, !content.isEmpty {
                    _ = op.finish(.success(ReadResult(data: content, atEnd: isComplete)))
                } else if let error {
                    _ = op.finish(.failure(error))
                } else {
                    _ = op.finish(.success(ReadResult(data: nil, atEnd: true)))
                }
            }
        }
        return (result.data, result.atEnd)
    }

    public func writeOnce(_ data: Data, timeout: TimeInterval) async throws {
        if data.isEmpty {
            let err: Error? = lock.withLock {
                if let terminalError { return terminalError }
                if closed || !started { return StreamError.closed }
                return nil
            }
            if let err { throw err }
            return
        }

        let _: Void = try await runOperation(timeout: timeout) { connection, op in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    _ = op.finish(.failure(error))
                } else {
                    _ = op.finish(.success(()))
                }
            })
        }
    }

    private func runOperation<T: Sendable>(
        timeout: TimeInterval,
        start: (NWConnection, PendingOperation<T>) -> Void
    ) async throws -> T {
        let op = PendingOperation<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                let id = allocateWaiterID()
                let timeoutItem = DispatchWorkItem { [weak self] in
                    if op.finish(.failure(StreamError.timedOut)) {
                        self?.fail(StreamError.timedOut)
                    }
                }
                guard op.attach(
                    continuation,
                    timeoutItem: timeoutItem,
                    onFinish: { [weak self] in self?.removeWaiter(id) }
                ) else {
                    return
                }
                let registration: Result<NWConnection, Error> = lock.withLock {
                    if let error = terminalError { return .failure(error) }
                    if closed || !started { return .failure(StreamError.closed) }
                    guard let conn = connection else { return .failure(StreamError.invalidPort) }
                    waiters[id] = { error in _ = op.finish(.failure(error)) }
                    return .success(conn)
                }
                switch registration {
                case .failure(let error):
                    _ = op.finish(.failure(error))
                case .success(let conn):
                    if op.isFinished {
                        removeWaiter(id)
                        return
                    }
                    if timeout.isFinite {
                        queue.asyncAfter(deadline: .now() + max(0, timeout), execute: timeoutItem)
                    }
                    start(conn, op)
                }
            }
        } onCancel: {
            if op.finish(.failure(CancellationError())) {
                self.fail(StreamError.closed)
            }
        }
    }

    private func allocateWaiterID() -> UInt64 {
        lock.withLock {
            nextWaiterID &+= 1
            return nextWaiterID
        }
    }

    private func removeWaiter(_ id: UInt64) {
        lock.withLock {
            _ = waiters.removeValue(forKey: id)
        }
    }

    private func markEOF() {
        lock.withLock {
            receivedEOF = true
        }
    }

    private func fail(_ error: Error) {
        let pending: [@Sendable (Error) -> Void] = lock.withLock {
            if terminalError == nil { terminalError = error }
            let wasClosed = closed
            closed = true
            if !wasClosed, let conn = connection {
                conn.stateUpdateHandler = nil
                conn.cancel()
            }
            let callbacks = Array(waiters.values)
            waiters.removeAll()
            return callbacks
        }
        for callback in pending {
            callback(error)
        }
    }
}

/// Coordinates exactly-once resumption of a single async read or write across I/O completion,
/// timeout, stream failure/close, and Swift task cancellation.
private final class PendingOperation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var earlyResult: Result<T, Error>?
    private var finished = false
    private var timeoutItem: DispatchWorkItem?
    private var onFinish: (@Sendable () -> Void)?

    var isFinished: Bool {
        lock.lock()
        let value = finished
        lock.unlock()
        return value
    }

    func attach(
        _ continuation: CheckedContinuation<T, Error>,
        timeoutItem: DispatchWorkItem,
        onFinish: @escaping @Sendable () -> Void
    ) -> Bool {
        lock.lock()
        if let result = earlyResult {
            earlyResult = nil
            lock.unlock()
            timeoutItem.cancel()
            onFinish()
            continuation.resume(with: result)
            return false
        }
        self.continuation = continuation
        self.timeoutItem = timeoutItem
        self.onFinish = onFinish
        lock.unlock()
        return true
    }

    func finish(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return false
        }
        finished = true
        guard let continuation = self.continuation.take() else {
            earlyResult = result
            lock.unlock()
            return true
        }
        let item = self.timeoutItem.take()
        let cleanup = self.onFinish.take()
        lock.unlock()

        item?.cancel()
        cleanup?()
        continuation.resume(with: result)
        return true
    }
}

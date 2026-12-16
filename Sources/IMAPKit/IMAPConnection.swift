import Foundation
import Network

public enum IMAPError: LocalizedError, Sendable {
    case signInRefused(String)
    case refused(String)
    case closed
    case malformed(String)

    public var errorDescription: String? {
        switch self {
        case .signInRefused(let why): "The IMAP server refused the sign-in (\(why))."
        case .refused(let why): "The IMAP server refused a command (\(why))."
        case .closed: "The IMAP connection closed."
        case .malformed(let what): "The IMAP server’s answer couldn’t be read (\(what))."
        }
    }
}

/// A TLS (or plain TCP for tests) connection reading whole IMAP responses (literals included).
public actor IMAPConnection {
    private let stream: TLSStream
    private var buffer: [UInt8] = []
    private var bufferStart = 0

    public init(host: String, port: Int, useTLS: Bool = true) {
        self.init(host: host, port: port, security: useTLS ? .tls : .none)
    }

    public init(host: String, port: Int, security: TransportSecurity) {
        let params = NWParameters.mailParameters(host: host, security: security, startTLSFramer: IMAPStartTLSFramer.definition)
        stream = TLSStream(host: host, port: port, parameters: params)
    }

    deinit { stream.close() }

    public func open() async throws {
        stream.open()
    }

    public func close() {
        stream.close()
    }

    public func send(_ data: Data) async throws {
        do {
            try await stream.writeOnce(data, timeout: 60)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw IMAPError.closed
        }
    }

    /// One response, parsed.
    public func readResponse() async throws -> [IMAPValue] {
        try await readResponse(timeout: 120)
    }

    /// One response, parsed; it must start within `timeout` seconds (else the connection counts as gone).
    public func readResponse(timeout: Double) async throws -> [IMAPValue] {
        do {
            return try await readWholeResponse(firstLineTimeout: timeout)
        } catch let error as IMAPError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw IMAPError.closed
        }
    }

    private func readWholeResponse(firstLineTimeout: Double) async throws -> [IMAPValue] {
        var segments: [IMAPResponseParser.Segment] = []
        var first = true
        while true {
            let line = try await readLine(timeout: first ? firstLineTimeout : 120)
            first = false
            segments.append(.text(line))
            // A line ending in "{n}" (or "{n+}") is followed by n bytes, then the response goes on.
            guard line.last == UInt8(ascii: "}"), let open = line.lastIndex(of: UInt8(ascii: "{")),
                let count = Int(String(decoding: line[(open + 1)..<(line.count - 1)].filter { $0 != UInt8(ascii: "+") }, as: UTF8.self))
            else { break }
            segments.append(.literal(try await readBytes(count)))
        }
        return IMAPResponseParser.parse(segments)
    }

    private func fill(timeout: Double = 120) async throws {
        let (data, atEnd) = try await stream.readOnce(minLength: 1, maxLength: 1 << 20, timeout: timeout)
        if let data, !data.isEmpty {
            if bufferStart > 0, bufferStart > buffer.count / 2 {
                buffer.removeFirst(bufferStart)
                bufferStart = 0
            }
            buffer.append(contentsOf: data)
        } else if atEnd {
            throw IMAPError.closed
        }
    }

    private func readLine(timeout: Double = 120) async throws -> [UInt8] {
        while true {
            if let end = buffer[bufferStart...].firstIndex(of: 0x0A) {
                var line = Array(buffer[bufferStart..<end])
                if line.last == 0x0D { line.removeLast() }
                bufferStart = end + 1
                return line
            }
            try await fill(timeout: timeout)
        }
    }

    private func readBytes(_ count: Int) async throws -> Data {
        while buffer.count - bufferStart < count { try await fill() }
        let data = Data(buffer[bufferStart..<(bufferStart + count)])
        bufferStart += count
        return data
    }
}

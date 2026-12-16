import Foundation
import Network

public enum SMTPError: LocalizedError, Sendable {
    case signInRefused(String)
    case refused(code: Int, String)
    case closed

    public var errorDescription: String? {
        switch self {
        case .signInRefused(let why): "The SMTP server refused the sign-in (\(why))."
        case .refused(let code, let why): "The SMTP server refused the message (\(code) \(why))."
        case .closed: "The SMTP connection closed."
        }
    }
}

/// Authentication mechanism for an SMTP session.
public enum SMTPAuth: Sendable {
    case password(username: String, password: String)
    case xoauth2(email: String, token: String)
    case oauthBearer(email: String, token: String, host: String, port: Int)
}

/// Standard SMTP client over TLS (465) or STARTTLS (587), supporting AUTH PLAIN, AUTH LOGIN, XOAUTH2, and OAUTHBEARER.
public actor SMTPClient {
    private let host: String
    private let port: Int
    private let security: TransportSecurity
    private let authProvider: @Sendable () async throws -> SMTPAuth

    public init(host: String, port: Int = 465, useTLS: Bool = true, auth: SMTPAuth) {
        self.init(host: host, port: port, security: useTLS ? .tls : .none, auth: auth)
    }

    public init(host: String, port: Int = 465, security: TransportSecurity, auth: SMTPAuth) {
        self.host = host
        self.port = port
        self.security = security
        self.authProvider = { auth }
    }

    public init(host: String, port: Int = 465, useTLS: Bool = true, authProvider: @escaping @Sendable () async throws -> SMTPAuth) {
        self.init(host: host, port: port, security: useTLS ? .tls : .none, authProvider: authProvider)
    }

    public init(host: String, port: Int = 465, security: TransportSecurity, authProvider: @escaping @Sendable () async throws -> SMTPAuth) {
        self.host = host
        self.port = port
        self.security = security
        self.authProvider = authProvider
    }

    /// Connects and authenticates, then disconnects cleanly (for verifying credentials).
    public func verify() async throws {
        let connection = SMTPConnection(host: host, port: port, security: security)
        connection.open()
        defer { connection.close() }
        if security != .startTLS { try expect(220, try await connection.reply()) }
        try await connection.send("EHLO mailmatej.local")
        let ehlo = try await connection.reply()
        try expect(250, ehlo)
        try await authenticate(connection, ehlo: ehlo)
        try? await connection.send("QUIT")
    }

    /// Delivers `message` (a whole RFC 5322 message) to `recipients` with envelope sender `mailFrom`.
    public func send(_ message: Data, from mailFrom: String, to recipients: [String]) async throws {
        let connection = SMTPConnection(host: host, port: port, security: security)
        connection.open()
        defer { connection.close() }
        if security != .startTLS { try expect(220, try await connection.reply()) }
        try await connection.send("EHLO mailmatej.local")
        let ehlo = try await connection.reply()
        try expect(250, ehlo)
        try await authenticate(connection, ehlo: ehlo)
        let eightBit = ehlo.lines.contains { $0.uppercased().hasPrefix("8BITMIME") }
        try await connection.send("MAIL FROM:<\(mailFrom)>" + (eightBit ? " BODY=8BITMIME" : ""))
        try expect(250, try await connection.reply())
        for recipient in recipients {
            try await connection.send("RCPT TO:<\(recipient)>")
            let reply = try await connection.reply()
            guard reply.code == 250 || reply.code == 251 else { throw SMTPError.refused(code: reply.code, reply.text) }
        }
        try await connection.send("DATA")
        try expect(354, try await connection.reply())
        try await connection.write(Self.dataLines(message))
        try expect(250, try await connection.reply())
        try? await connection.send("QUIT")
    }

    private func authenticate(_ connection: SMTPConnection, ehlo: SMTPConnection.Reply) async throws {
        let auth = try await authProvider()
        switch auth {
        case .password(let username, let password):
            let authLines = ehlo.lines.filter { $0.uppercased().hasPrefix("AUTH ") || $0.uppercased().hasPrefix("AUTH=") }
            let mechanisms = Set(authLines.flatMap { $0.uppercased().split(whereSeparator: { $0 == " " || $0 == "=" }).map(String.init) })
            let preferLogin = !mechanisms.contains("PLAIN") && mechanisms.contains("LOGIN")
            if preferLogin {
                try await authLogin(connection, username: username, password: password)
            } else {
                let sasl = Data("\0\(username)\0\(password)".utf8).base64EncodedString()
                try await connection.send("AUTH PLAIN \(sasl)")
                let reply = try await connection.reply()
                if reply.code == 504 && mechanisms.contains("LOGIN") {
                    try await authLogin(connection, username: username, password: password)
                } else if reply.code != 235 {
                    throw SMTPError.signInRefused("\(reply.code) \(reply.text)")
                }
            }
        case .xoauth2(let email, let token):
            let sasl = Data("user=\(email)\u{1}auth=Bearer \(token)\u{1}\u{1}".utf8).base64EncodedString()
            try await connection.send("AUTH XOAUTH2 \(sasl)")
            var reply = try await connection.reply()
            if reply.code == 334 {
                try await connection.send("")
                reply = try await connection.reply()
            }
            guard reply.code == 235 else { throw SMTPError.signInRefused("\(reply.code) \(reply.text)") }
        case .oauthBearer(let email, let token, let host, let port):
            let sasl = Data("n,a=\(email),\u{1}host=\(host)\u{1}port=\(port)\u{1}auth=Bearer \(token)\u{1}\u{1}".utf8)
                .base64EncodedString()
            try await connection.send("AUTH OAUTHBEARER \(sasl)")
            var reply = try await connection.reply()
            if reply.code == 334 {
                try await connection.send("\u{1}")
                reply = try await connection.reply()
            }
            guard reply.code == 235 else { throw SMTPError.signInRefused("\(reply.code) \(reply.text)") }
        }
    }

    private func authLogin(_ connection: SMTPConnection, username: String, password: String) async throws {
        try await connection.send("AUTH LOGIN")
        let uPrompt = try await connection.reply()
        guard uPrompt.code == 334 else { throw SMTPError.signInRefused("\(uPrompt.code) \(uPrompt.text)") }
        try await connection.send(Data(username.utf8).base64EncodedString())
        let pPrompt = try await connection.reply()
        guard pPrompt.code == 334 else { throw SMTPError.signInRefused("\(pPrompt.code) \(pPrompt.text)") }
        try await connection.send(Data(password.utf8).base64EncodedString())
        let done = try await connection.reply()
        guard done.code == 235 else { throw SMTPError.signInRefused("\(done.code) \(done.text)") }
    }

    private func expect(_ code: Int, _ reply: SMTPConnection.Reply) throws {
        guard reply.code == code else { throw SMTPError.refused(code: reply.code, reply.text) }
    }

    /// A message as DATA sends it: lines ending in CRLF (a bare LF made one), a line starting with "."
    /// given another (RFC 5321 §4.5.2), and the closing "." line.
    public static func dataLines(_ message: Data) -> Data {
        var out = Data()
        out.reserveCapacity(message.count + message.count / 50 + 5)
        var lineStart = true
        var previous: UInt8 = 0
        for byte in message {
            if lineStart, byte == UInt8(ascii: ".") { out.append(UInt8(ascii: ".")) }
            if byte == 0x0A, previous != 0x0D { out.append(0x0D) }
            out.append(byte)
            lineStart = byte == 0x0A
            previous = byte
        }
        if !lineStart { out.append(contentsOf: [0x0D, 0x0A]) }
        out.append(contentsOf: Array(".\r\n".utf8))
        return out
    }
}

/// A TLS (or plain TCP for tests) connection to an SMTP server: commands as lines, replies as their code and text lines.
public final class SMTPConnection: @unchecked Sendable {
    public struct Reply: Sendable {
        public var code: Int
        /// Each line's text after the code ("PIPELINING", "8BITMIME", …).
        public var lines: [String]
        public var text: String { lines.joined(separator: " ") }

        public init(code: Int, lines: [String]) {
            self.code = code
            self.lines = lines
        }
    }

    private let stream: TLSStream
    private var buffer: [UInt8] = []
    private let timeout: Double

    public convenience init(host: String, port: Int, useTLS: Bool = true, timeout: Double = 120) {
        self.init(host: host, port: port, security: useTLS ? .tls : .none, timeout: timeout)
    }

    public init(host: String, port: Int, security: TransportSecurity, timeout: Double = 120) {
        let params = NWParameters.mailParameters(host: host, security: security, startTLSFramer: SMTPStartTLSFramer.definition)
        stream = TLSStream(host: host, port: port, parameters: params)
        self.timeout = timeout
    }

    deinit { stream.close() }

    public func open() {
        stream.open()
    }

    public func close() {
        stream.close()
    }

    public func send(_ line: String) async throws {
        try await write(Data((line + "\r\n").utf8))
    }

    public func write(_ data: Data) async throws {
        do {
            try await stream.writeOnce(data, timeout: timeout)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SMTPError.closed
        }
    }

    /// One reply: "250-…" lines go on, "250 …" ends it.
    public func reply() async throws -> Reply {
        var lines: [String] = []
        while true {
            let line = try await readLine()
            guard let parsed = Self.parse(line) else { throw SMTPError.closed }
            lines.append(parsed.text)
            if parsed.last { return Reply(code: parsed.code, lines: lines) }
        }
    }

    /// "250-SIZE 35882577" → (250, "SIZE 35882577", false); "250 OK" → (250, "OK", true).
    public static func parse(_ line: String) -> (code: Int, text: String, last: Bool)? {
        guard line.count >= 3, let code = Int(line.prefix(3)) else { return nil }
        let rest = line.dropFirst(3)
        return (code, String(rest.dropFirst()), rest.first != "-")
    }

    private func readLine() async throws -> String {
        while true {
            if let end = buffer.firstIndex(of: 0x0A) {
                var line = Array(buffer[..<end])
                if line.last == 0x0D { line.removeLast() }
                buffer.removeFirst(end + 1)
                return String(decoding: line, as: UTF8.self)
            }
            let data: Data?, atEnd: Bool
            do {
                (data, atEnd) = try await stream.readOnce(minLength: 1, maxLength: 65536, timeout: timeout)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw SMTPError.closed
            }
            if let data, !data.isEmpty { buffer.append(contentsOf: data) } else if atEnd { throw SMTPError.closed }
        }
    }
}

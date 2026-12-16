import Foundation
import Network
import Security

/// How TLS is negotiated on an IMAP or SMTP connection.
public enum TransportSecurity: String, Codable, Sendable, Hashable {
    /// Implicit TLS from byte 0 (e.g. IMAPS on 993, SMTPS on 465).
    case tls
    /// Plaintext greeting + `STARTTLS` upgrade to TLS (e.g. SMTP on 587, IMAP on 143).
    case startTLS
    /// Unencrypted TCP (local development / unit tests only).
    case none
}

/// Pure state machine for the plaintext SMTP STARTTLS preamble:
/// reads `220` greeting → sends `EHLO` → reads `250` reply → sends `STARTTLS` → reads `220` → upgrades.
public struct SMTPStartTLSStateMachine: Sendable {
    public enum Action: Equatable, Sendable {
        case wait
        case send(String)
        case upgrade
        case fail
    }

    private enum Phase { case greeting, ehlo, startTLS, done, failed }
    private var phase: Phase = .greeting
    private var ehloAdvertisedStartTLS = false

    public init() {}

    public mutating func handleLine(_ line: String) -> Action {
        guard line.count >= 3, let code = Int(line.prefix(3)) else {
            phase = .failed
            return .fail
        }
        let rest = line.dropFirst(3)
        let isContinuation = rest.first == "-"
        let text = String(rest.dropFirst())

        switch phase {
        case .greeting:
            guard code == 220 else {
                phase = .failed
                return .fail
            }
            if isContinuation { return .wait }
            phase = .ehlo
            return .send("EHLO mailmatej.local\r\n")

        case .ehlo:
            guard code == 250 else {
                phase = .failed
                return .fail
            }
            if text.uppercased().hasPrefix("STARTTLS") { ehloAdvertisedStartTLS = true }
            if isContinuation { return .wait }
            guard ehloAdvertisedStartTLS else {
                phase = .failed
                return .fail
            }
            phase = .startTLS
            return .send("STARTTLS\r\n")

        case .startTLS:
            guard code == 220 else {
                phase = .failed
                return .fail
            }
            if isContinuation { return .wait }
            phase = .done
            return .upgrade

        case .done:
            return .wait
        case .failed:
            return .fail
        }
    }
}

/// Pure state machine for the plaintext IMAP STARTTLS preamble:
/// reads `* OK` greeting → sends `s0 STARTTLS` → reads `s0 OK` → upgrades.
public struct IMAPStartTLSStateMachine: Sendable {
    public enum Action: Equatable, Sendable {
        case wait
        case send(String)
        case upgrade
        case fail
    }

    private enum Phase { case greeting, startTLS, done, failed }
    private var phase: Phase = .greeting

    public init() {}

    public mutating func handleLine(_ line: String) -> Action {
        let upper = line.uppercased()
        switch phase {
        case .greeting:
            guard upper.hasPrefix("* OK") else {
                phase = .failed
                return .fail
            }
            phase = .startTLS
            return .send("s0 STARTTLS\r\n")

        case .startTLS:
            if upper.hasPrefix("* ") { return .wait }
            if upper.hasPrefix("S0 OK") {
                phase = .done
                return .upgrade
            }
            phase = .failed
            return .fail

        case .done:
            return .wait
        case .failed:
            return .fail
        }
    }
}

/// `NWProtocolFramer` placed directly beneath `NWProtocolTLS` in `NWParameters` to negotiate SMTP STARTTLS.
final class SMTPStartTLSFramer: NWProtocolFramerImplementation {
    static let label = "MailMateJ.SMTPStartTLS"
    static let definition = NWProtocolFramer.Definition(implementation: SMTPStartTLSFramer.self)

    private var machine = SMTPStartTLSStateMachine()
    private var buffer: [UInt8] = []
    private var upgraded = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !upgraded else { return 0 }
        var closed = false
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { bytes, isComplete in
            if let bytes, !bytes.isEmpty { self.buffer.append(contentsOf: bytes) }
            if isComplete { closed = true }
            return bytes?.count ?? 0
        }
        while let nl = buffer.firstIndex(of: 0x0A) {
            var lineBytes = Array(buffer[..<nl])
            if lineBytes.last == 0x0D { lineBytes.removeLast() }
            buffer.removeFirst(nl + 1)
            let line = String(decoding: lineBytes, as: UTF8.self)
            switch machine.handleLine(line) {
            case .wait:
                continue
            case .send(let cmd):
                framer.writeOutput(data: Data(cmd.utf8))
            case .upgrade:
                upgraded = true
                framer.passThroughInput()
                framer.passThroughOutput()
                framer.markReady()
                return 0
            case .fail:
                framer.markFailed(error: .posix(.EPROTO))
                return 0
            }
        }
        if closed && !upgraded {
            framer.markFailed(error: .posix(.ECONNRESET))
        }
        return 0
    }
}

/// `NWProtocolFramer` placed directly beneath `NWProtocolTLS` in `NWParameters` to negotiate IMAP STARTTLS.
final class IMAPStartTLSFramer: NWProtocolFramerImplementation {
    static let label = "MailMateJ.IMAPStartTLS"
    static let definition = NWProtocolFramer.Definition(implementation: IMAPStartTLSFramer.self)

    private var machine = IMAPStartTLSStateMachine()
    private var buffer: [UInt8] = []
    private var upgraded = false

    required init(framer: NWProtocolFramer.Instance) {}

    func start(framer: NWProtocolFramer.Instance) -> NWProtocolFramer.StartResult { .willMarkReady }
    func wakeup(framer: NWProtocolFramer.Instance) {}
    func stop(framer: NWProtocolFramer.Instance) -> Bool { true }
    func cleanup(framer: NWProtocolFramer.Instance) {}

    func handleOutput(framer: NWProtocolFramer.Instance, message: NWProtocolFramer.Message, messageLength: Int, isComplete: Bool) {
        try? framer.writeOutputNoCopy(length: messageLength)
    }

    func handleInput(framer: NWProtocolFramer.Instance) -> Int {
        guard !upgraded else { return 0 }
        var closed = false
        _ = framer.parseInput(minimumIncompleteLength: 1, maximumLength: 65536) { bytes, isComplete in
            if let bytes, !bytes.isEmpty { self.buffer.append(contentsOf: bytes) }
            if isComplete { closed = true }
            return bytes?.count ?? 0
        }
        while let nl = buffer.firstIndex(of: 0x0A) {
            var lineBytes = Array(buffer[..<nl])
            if lineBytes.last == 0x0D { lineBytes.removeLast() }
            buffer.removeFirst(nl + 1)
            let line = String(decoding: lineBytes, as: UTF8.self)
            switch machine.handleLine(line) {
            case .wait:
                continue
            case .send(let cmd):
                framer.writeOutput(data: Data(cmd.utf8))
            case .upgrade:
                upgraded = true
                framer.passThroughInput()
                framer.passThroughOutput()
                framer.markReady()
                return 0
            case .fail:
                framer.markFailed(error: .posix(.EPROTO))
                return 0
            }
        }
        if closed && !upgraded {
            framer.markFailed(error: .posix(.ECONNRESET))
        }
        return 0
    }
}

extension NWParameters {
    /// Builds `NWParameters` for implicit TLS, STARTTLS (with protocol framer beneath `NWProtocolTLS`), or plain TCP.
    static func mailParameters(host: String, security: TransportSecurity, startTLSFramer: NWProtocolFramer.Definition) -> NWParameters {
        switch security {
        case .none:
            return .tcp
        case .tls:
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
            return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
        case .startTLS:
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, host)
            let params = NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
            // Application protocols are ordered top-to-bottom: TLS on top, STARTTLS framer directly over TCP.
            params.defaultProtocolStack.applicationProtocols.append(NWProtocolFramer.Options(definition: startTLSFramer))
            return params
        }
    }
}

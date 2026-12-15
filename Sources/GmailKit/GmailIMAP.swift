import Foundation
import IMAPKit

/// Gmail over IMAP (imap.gmail.com), signed in with the same Google token as the API (XOAUTH2), for
/// downloading whole messages fast: IMAP isn't metered per message as the Gmail API is (60 quota units
/// a message against 6,000 a minute), only by volume (about 2.5 GB a day). Downloads only read
/// (mailboxes EXAMINEd, bodies fetched with BODY.PEEK); the one thing written is flags the API has
/// nothing for (replied, forwarded). Gmail's extensions give what the API would: each message's Gmail id
/// (X-GM-MSGID, the API's id in decimal), thread (X-GM-THRID) and labels (X-GM-LABELS).
public actor GmailIMAP {
    public struct Message: Sendable {
        public var uid: UInt32
        /// The API's message id (hex).
        public var gmailId: String
        /// The API's thread id (hex).
        public var threadId: String?
        /// Labels as IMAP names them: "\\Inbox", "\\Sent", "\\Important", "Work/Clients".
        public var labels: [String]
        public var flags: Set<String>
        public var internalDate: Date?
        public var size: Int?
        public var raw: Data?
    }

    /// The special mailboxes: everything outside Spam and Trash, Spam, Trash.
    public struct Folders: Sendable {
        public var all: String?
        public var spam: String?
        public var trash: String?

        public init(all: String? = nil, spam: String? = nil, trash: String? = nil) {
            self.all = all
            self.spam = spam
            self.trash = trash
        }
    }

    public enum IMAPError: LocalizedError, Sendable {
        case signInRefused(String)
        case refused(String)
        case closed
        case malformed(String)

        public var errorDescription: String? {
            switch self {
            case .signInRefused(let why): "Gmail’s IMAP refused the sign-in (\(why))."
            case .refused(let why): "Gmail’s IMAP refused a command (\(why))."
            case .closed: "Gmail’s IMAP connection closed."
            case .malformed(let what): "Gmail’s IMAP answer couldn’t be read (\(what))."
            }
        }
    }

    private let email: String
    private let tokens: GoogleTokenSource
    private let host: String
    private var connection: IMAPConnection?
    private var tag = 0

    public init(email: String, tokens: GoogleTokenSource, host: String = "imap.gmail.com") {
        self.email = email
        self.tokens = tokens
        self.host = host
    }

    // MARK: Session

    /// Connects and signs in (once; later calls reuse the connection).
    public func connect() async throws {
        guard connection == nil else { return }
        let connection = IMAPConnection(host: host, port: 993)
        try await mapError {
            try await connection.open()
            _ = try await connection.readResponse()  // the greeting
        }
        self.connection = connection
        do {
            let token = try await tokens.accessToken()
            let sasl = Data("user=\(email)\u{1}auth=Bearer \(token)\u{1}\u{1}".utf8).base64EncodedString()
            _ = try await command("AUTHENTICATE XOAUTH2 \(sasl)", onContinuation: Data("\r\n".utf8))
        } catch IMAPError.refused(let why) {
            await close()
            throw IMAPError.signInRefused(why)
        } catch {
            await close()
            throw error
        }
    }

    public func close() async {
        if let connection {
            _ = try? await connection.send(Data("\(nextTag()) LOGOUT\r\n".utf8))
            await connection.close()
        }
        connection = nil
    }

    /// The special mailboxes, by their special-use attributes (names differ by language).
    public func folders() async throws -> Folders {
        var folders = Folders()
        for response in try await command(#"LIST "" "*""#) {
            guard response.count >= 4, response[0].atom == "LIST", case .list(let attributes) = response[1],
                let name = response[3].text
            else { continue }
            let flags = Set(attributes.compactMap(\.atom).map { $0.lowercased() })
            if flags.contains("\\all") { folders.all = name }
            if flags.contains("\\junk") { folders.spam = name }
            if flags.contains("\\trash") { folders.trash = name }
        }
        return folders
    }

    /// Opens a mailbox read-only.
    public func examine(_ mailbox: String) async throws {
        _ = try await command("EXAMINE \(Self.quoted(mailbox))")
    }

    /// Every message in the open mailbox: its UID, Gmail id and size; from `first`, those with that UID
    /// or a higher one (or, with none, the newest: IMAP takes "n:*" either way round).
    public func index(from first: UInt32 = 1) async throws -> [(uid: UInt32, gmailId: String, size: Int)] {
        try await index("\(first):*")
    }

    /// These messages of the open mailbox (by UID): their UIDs, Gmail ids and sizes.
    public func index(uids: [UInt32]) async throws -> [(uid: UInt32, gmailId: String, size: Int)] {
        uids.isEmpty ? [] : try await index(Self.uidSet(uids))
    }

    private func index(_ uidSet: String) async throws -> [(uid: UInt32, gmailId: String, size: Int)] {
        try await command("UID FETCH \(uidSet) (UID X-GM-MSGID RFC822.SIZE)").compactMap { response in
            guard let fields = Self.fetchFields(response), let uid = fields["UID"]?.atom.flatMap({ UInt32($0) }),
                let id = fields["X-GM-MSGID"]?.atom.flatMap({ UInt64($0) })
            else { return nil }
            return (uid, String(id, radix: 16), fields["RFC822.SIZE"]?.atom.flatMap { Int($0) } ?? 0)
        }
    }

    /// Messages of the open mailbox: labels, flags, dates and sizes, and with `bodies` the whole message.
    public func fetch(_ uids: [UInt32], bodies: Bool) async throws -> [Message] {
        guard !uids.isEmpty else { return [] }
        let items = "UID X-GM-MSGID X-GM-THRID X-GM-LABELS FLAGS INTERNALDATE RFC822.SIZE" + (bodies ? " BODY.PEEK[]" : "")
        return try await command("UID FETCH \(Self.uidSet(uids)) (\(items))").compactMap { response in
            guard let fields = Self.fetchFields(response), let uid = fields["UID"]?.atom.flatMap({ UInt32($0) }),
                let id = fields["X-GM-MSGID"]?.atom.flatMap({ UInt64($0) })
            else { return nil }
            let labels: [String] = {
                guard case .list(let values)? = fields["X-GM-LABELS"] else { return [] }
                return values.compactMap(\.text).map(Self.decodeModifiedUTF7)
            }()
            let flags: Set<String> = {
                guard case .list(let values)? = fields["FLAGS"] else { return [] }
                return Set(values.compactMap(\.atom))
            }()
            return Message(
                uid: uid, gmailId: String(id, radix: 16),
                threadId: fields["X-GM-THRID"]?.atom.flatMap { UInt64($0) }.map { String($0, radix: 16) },
                labels: labels, flags: flags, internalDate: fields["INTERNALDATE"]?.text.flatMap(Self.internalDate),
                size: fields["RFC822.SIZE"]?.atom.flatMap { Int($0) }, raw: fields["BODY[]"]?.data)
        }
    }

    // MARK: Flags

    /// A mailbox opened with CONDSTORE (RFC 7162): what its UIDs and mod-sequences are good for.
    public struct Opened: Sendable {
        public var uidValidity: UInt32?
        public var highestModSeq: UInt64?
    }

    /// Opens a mailbox with CONDSTORE: read-write (SELECT), or read-only (EXAMINE).
    public func open(_ mailbox: String, readOnly: Bool) async throws -> Opened {
        Self.opened(try await command("\(readOnly ? "EXAMINE" : "SELECT") \(Self.quoted(mailbox)) (CONDSTORE)"))
    }

    /// UIDs of the open mailbox's messages an IMAP search finds ("ANSWERED", "X-GM-MSGID 123…").
    public func search(_ criteria: String) async throws -> [UInt32] {
        Self.searchResults(try await command("UID SEARCH \(criteria)"))
    }

    /// SELECT's or EXAMINE's untagged responses' codes: "OK [UIDVALIDITY 3] …", "OK [HIGHESTMODSEQ 9] …".
    static func opened(_ responses: [[IMAPValue]]) -> Opened {
        let parsed = IMAPClient.parseOpened(rawName: "", readOnly: true, responses: responses)
        return Opened(uidValidity: parsed.uidValidity, highestModSeq: parsed.highestModSeq)
    }

    /// The UIDs in SEARCH responses ("SEARCH 4 9 12 (MODSEQ 917)": CONDSTORE's list is skipped).
    static func searchResults(_ responses: [[IMAPValue]]) -> [UInt32] {
        IMAPCodec.searchResults(responses)
    }

    /// Flags of the open mailbox's messages, with their Gmail ids: of these UIDs, or of all whose flags or
    /// labels changed after the mod-sequence `changedSince` (CONDSTORE).
    public func flags(_ uids: [UInt32]?, changedSince: UInt64? = nil) async throws -> [(gmailId: String, flags: Set<String>)] {
        if let uids, uids.isEmpty { return [] }
        let modifier = changedSince.map { " (CHANGEDSINCE \($0))" } ?? ""
        return try await command("UID FETCH \(uids.map(Self.uidSet) ?? "1:*") (UID X-GM-MSGID FLAGS)\(modifier)").compactMap { response in
            guard let fields = Self.fetchFields(response), let id = fields["X-GM-MSGID"]?.atom.flatMap({ UInt64($0) }),
                case .list(let values)? = fields["FLAGS"]
            else { return nil }
            return (String(id, radix: 16), Set(values.compactMap(\.atom)))
        }
    }

    /// Adds or removes flags on messages of the open (SELECTed) mailbox.
    public func store(_ uids: [UInt32], flags: [String], add: Bool) async throws {
        guard !uids.isEmpty, !flags.isEmpty else { return }
        _ = try await command("UID STORE \(Self.uidSet(uids)) \(add ? "+" : "-")FLAGS.SILENT (\(flags.joined(separator: " ")))")
    }

    // MARK: IDLE

    public func idle(for durationSeconds: Double, timeout: Double = 20, onChange: @Sendable () -> Void) async throws {
        guard let connection else { throw IMAPError.closed }
        let tag = nextTag()
        try await mapError { try await connection.send(Data("\(tag) IDLE\r\n".utf8)) }
        while true {  // "+ idling"
            let response = try await mapError { try await connection.readResponse(timeout: timeout) }
            if response.first?.atom == "+" { break }
            if response.first?.atom == tag { throw IMAPError.refused("IDLE") }
        }
        let finished = Finished()
        let renewal = Task {
            try? await Task.sleep(nanoseconds: UInt64(max(0, durationSeconds) * 1_000_000_000.0))
            guard !finished.isSet else { return }
            try? await connection.send(Data("DONE\r\n".utf8))
            try? await Task.sleep(nanoseconds: UInt64(max(0, timeout) * 1_000_000_000.0))
            if !finished.isSet { await connection.close() }
        }
        defer {
            finished.set()
            renewal.cancel()
        }
        let wait = durationSeconds + timeout + 60
        while true {
            let response = try await mapError { try await connection.readResponse(timeout: wait) }
            if response.first?.atom == tag { return }
            if response.first?.atom == "*", response.count >= 3,
                let kind = response[2].atom?.uppercased(), ["EXISTS", "EXPUNGE", "FETCH"].contains(kind)
            {
                onChange()
            }
        }
    }

    private final class Finished: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    // MARK: Commands

    private func nextTag() -> String {
        tag += 1
        return "m\(tag)"
    }

    private func command(_ text: String, onContinuation: Data? = nil) async throws -> [[IMAPValue]] {
        guard let connection else { throw IMAPError.closed }
        let tag = nextTag()
        try await mapError { try await connection.send(Data("\(tag) \(text)\r\n".utf8)) }
        var untagged: [[IMAPValue]] = []
        while true {
            let response = try await mapError { try await connection.readResponse() }
            guard let first = response.first?.atom else { continue }
            if first == "*" {
                untagged.append(Array(response.dropFirst()))
            } else if first == "+" {
                try await mapError { try await connection.send(onContinuation ?? Data("\r\n".utf8)) }
            } else if first == tag {
                let status = response.count > 1 ? response[1].atom?.uppercased() : nil
                guard status == "OK" else {
                    throw IMAPError.refused(response.dropFirst(2).compactMap(\.text).joined(separator: " "))
                }
                return untagged
            }
        }
    }

    private func mapError<T>(_ work: () async throws -> T) async throws -> T {
        do {
            return try await work()
        } catch let error as IMAPKit.IMAPError {
            switch error {
            case .signInRefused(let why): throw IMAPError.signInRefused(why)
            case .refused(let why): throw IMAPError.refused(why)
            case .closed: throw IMAPError.closed
            case .malformed(let what): throw IMAPError.malformed(what)
            }
        }
    }

    // MARK: Values (forwarded to IMAPCodec)

    static func fetchFields(_ response: [IMAPValue]) -> [String: IMAPValue]? { IMAPCodec.fetchFields(response) }
    static func uidSet(_ uids: [UInt32]) -> String { IMAPCodec.uidSet(uids) }
    static func quoted(_ text: String) -> String { IMAPCodec.quoted(text) }
    static func internalDate(_ text: String) -> Date? { IMAPCodec.internalDate(text) }
    static func decodeModifiedUTF7(_ text: String) -> String { IMAPCodec.decodeModifiedUTF7(text) }
}

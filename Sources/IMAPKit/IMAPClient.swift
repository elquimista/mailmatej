import Foundation
import os

private let imapLog = Logger(subsystem: "app.mailmatej", category: "imap")

/// Authentication mechanism for an IMAP session.
public enum IMAPAuth: Sendable {
    case password(username: String, password: String)
    case xoauth2(email: String, token: String)
    case oauthBearer(email: String, token: String, host: String, port: Int)
}

/// Standard IMAP4rev1 client with modern extensions (SPECIAL-USE, CONDSTORE, MOVE, UIDPLUS,
/// OBJECTID, IDLE, ID), built on `IMAPConnection` / `TLSStream`.
public actor IMAPClient {
    public struct Mailbox: Sendable, Equatable {
        /// Exact IMAP wire name (may be modified UTF-7).
        public var rawName: String
        /// Decoded UTF-8 path.
        public var name: String
        /// Hierarchy delimiter (e.g. "/" or ".").
        public var delimiter: String?
        /// Lowercased attributes (e.g. "\\inbox", "\\sent", "\\noselect").
        public var attributes: Set<String>
        /// Normalized role ("inbox", "drafts", "sent", "archive", "junk", "trash"), if known from SPECIAL-USE or INBOX.
        public var role: String?
        public var isSelectable: Bool

        public init(
            rawName: String, name: String, delimiter: String?, attributes: Set<String>, role: String?, isSelectable: Bool
        ) {
            self.rawName = rawName
            self.name = name
            self.delimiter = delimiter
            self.attributes = attributes
            self.role = role
            self.isSelectable = isSelectable
        }
    }

    public struct OpenedMailbox: Sendable {
        public var rawName: String
        public var exists: Int
        public var uidValidity: UInt32?
        public var uidNext: UInt32?
        public var highestModSeq: UInt64?
        public var readOnly: Bool
        /// UIDs reported as expunged since `highestModSeq` when opened with RFC 7162 `QRESYNC`.
        public var vanished: [UInt32]
        /// Messages whose flags changed since `highestModSeq`, returned inline during `QRESYNC` open.
        public var changedMessages: [FetchedMessage]

        public init(
            rawName: String, exists: Int = 0, uidValidity: UInt32? = nil, uidNext: UInt32? = nil,
            highestModSeq: UInt64? = nil, readOnly: Bool = true, vanished: [UInt32] = [],
            changedMessages: [FetchedMessage] = []
        ) {
            self.rawName = rawName
            self.exists = exists
            self.uidValidity = uidValidity
            self.uidNext = uidNext
            self.highestModSeq = highestModSeq
            self.readOnly = readOnly
            self.vanished = vanished
            self.changedMessages = changedMessages
        }
    }

    public struct FolderStatus: Sendable, Equatable {
        public var messages: Int?
        public var unseen: Int?
        public var uidValidity: UInt32?
        public var uidNext: UInt32?
        public var highestModSeq: UInt64?

        public init(
            messages: Int? = nil, unseen: Int? = nil, uidValidity: UInt32? = nil, uidNext: UInt32? = nil,
            highestModSeq: UInt64? = nil
        ) {
            self.messages = messages
            self.unseen = unseen
            self.uidValidity = uidValidity
            self.uidNext = uidNext
            self.highestModSeq = highestModSeq
        }
    }

    public struct FetchedMessage: Sendable {
        public var uid: UInt32
        public var flags: Set<String>
        public var internalDate: Date?
        public var size: Int?
        /// RFC 8474 EMAILID, if advertised by the server (`OBJECTID`).
        public var emailId: String?
        /// RFC 8474 THREADID, if advertised by the server (`OBJECTID`).
        public var threadId: String?
        /// Raw RFC 5322 header block when fetched with `fetchHeaders`.
        public var headerData: Data?
        /// Full RFC 5322 raw message bytes when fetched with `fetchRaw`.
        public var raw: Data?

        public init(
            uid: UInt32, flags: Set<String> = [], internalDate: Date? = nil, size: Int? = nil,
            emailId: String? = nil, threadId: String? = nil, headerData: Data? = nil, raw: Data? = nil
        ) {
            self.uid = uid
            self.flags = flags
            self.internalDate = internalDate
            self.size = size
            self.emailId = emailId
            self.threadId = threadId
            self.headerData = headerData
            self.raw = raw
        }
    }

    public struct CopyResult: Sendable, Equatable {
        public var destUidValidity: UInt32
        /// Source UID → destination UID mapping from RFC 4315 `[COPYUID ...]`.
        public var uidMap: [UInt32: UInt32]

        public init(destUidValidity: UInt32, uidMap: [UInt32: UInt32]) {
            self.destUidValidity = destUidValidity
            self.uidMap = uidMap
        }
    }

    public struct AppendResult: Sendable, Equatable {
        public var uidValidity: UInt32
        public var uid: UInt32

        public init(uidValidity: UInt32, uid: UInt32) {
            self.uidValidity = uidValidity
            self.uid = uid
        }
    }

    private let host: String
    private let port: Int
    private let security: TransportSecurity
    private let authProvider: @Sendable () async throws -> IMAPAuth
    private var connection: IMAPConnection?
    private var tag = 0
    private var qresyncEnabled = false
    public private(set) var capabilities: Set<String> = []

    public init(host: String, port: Int = 993, useTLS: Bool = true, auth: IMAPAuth) {
        self.init(host: host, port: port, security: useTLS ? .tls : .none, auth: auth)
    }

    public init(host: String, port: Int = 993, security: TransportSecurity, auth: IMAPAuth) {
        self.host = host
        self.port = port
        self.security = security
        self.authProvider = { auth }
    }

    public init(host: String, port: Int = 993, useTLS: Bool = true, authProvider: @escaping @Sendable () async throws -> IMAPAuth) {
        self.init(host: host, port: port, security: useTLS ? .tls : .none, authProvider: authProvider)
    }

    public init(host: String, port: Int = 993, security: TransportSecurity, authProvider: @escaping @Sendable () async throws -> IMAPAuth) {
        self.host = host
        self.port = port
        self.security = security
        self.authProvider = authProvider
    }

    public var supportsCondstore: Bool { capabilities.contains("CONDSTORE") }
    public var supportsQResync: Bool { qresyncEnabled }
    public var supportsMove: Bool { capabilities.contains("MOVE") }
    public var supportsUIDPlus: Bool { capabilities.contains("UIDPLUS") }
    public var supportsObjectID: Bool { capabilities.contains("OBJECTID") }
    public var supportsIdle: Bool { capabilities.contains("IDLE") }
    public var supportsSpecialUse: Bool { capabilities.contains("SPECIAL-USE") }

    // MARK: Session

    /// Connects, authenticates, and loads post-login capabilities (idempotent when already connected).
    public func connect() async throws {
        guard connection == nil else { return }
        let conn = IMAPConnection(host: host, port: port, security: security)
        try await conn.open()
        self.connection = conn
        if security == .startTLS {
            // The plaintext greeting was consumed during STARTTLS upgrade; fetch fresh post-TLS capabilities.
            capabilities = []
        } else {
            let greeting = try await conn.readResponse()
            capabilities = IMAPCodec.capabilities(in: [greeting])
        }
        var stage = "pre-capability"
        do {
            if capabilities.isEmpty {
                let cap = try await command("CAPABILITY")
                capabilities.formUnion(IMAPCodec.capabilities(in: cap.all))
            }
            stage = "authenticate"
            let auth = try await authProvider()
            let authResult: CommandResult
            switch auth {
            case .password(let username, let password):
                if capabilities.contains("LOGINDISABLED") && capabilities.contains("AUTH=PLAIN") {
                    let sasl = Data("\0\(username)\0\(password)".utf8).base64EncodedString()
                    authResult = try await command("AUTHENTICATE PLAIN \(sasl)", onContinuation: Data("\r\n".utf8))
                } else {
                    authResult = try await command("LOGIN \(IMAPCodec.quoted(username)) \(IMAPCodec.quoted(password))")
                }
            case .xoauth2(let email, let token):
                let sasl = Data("user=\(email)\u{1}auth=Bearer \(token)\u{1}\u{1}".utf8).base64EncodedString()
                authResult = try await command("AUTHENTICATE XOAUTH2 \(sasl)", onContinuation: Data("\r\n".utf8))
            case .oauthBearer(let email, let token, let host, let port):
                let sasl = Data("n,a=\(email),\u{1}host=\(host)\u{1}port=\(port)\u{1}auth=Bearer \(token)\u{1}\u{1}".utf8)
                    .base64EncodedString()
                authResult = try await command("AUTHENTICATE OAUTHBEARER \(sasl)", onContinuation: Data("\r\n".utf8))
            }
            stage = "post-capability"
            let postCaps = IMAPCodec.capabilities(in: authResult.all)
            if !postCaps.isEmpty {
                capabilities = postCaps
            } else {
                let cap = try await command("CAPABILITY")
                capabilities = IMAPCodec.capabilities(in: cap.all)
            }
            if capabilities.contains("ID") {
                _ = try? await command(#"ID ("name" "MailMateJ" "version" "1.0")"#)
            }
            if capabilities.contains("QRESYNC") && capabilities.contains("ENABLE") {
                if (try? await command("ENABLE QRESYNC")) != nil {
                    qresyncEnabled = true
                }
            }
        } catch IMAPError.refused(let why) {
            imapLog.error("IMAP connect refused at \(stage, privacy: .public) on \(self.host, privacy: .public): \(why, privacy: .public)")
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
        capabilities = []
        qresyncEnabled = false
    }

    public func noop() async throws {
        _ = try await command("NOOP")
    }

    // MARK: Mailboxes

    /// Lists all mailboxes on the server with SPECIAL-USE attributes where available.
    public func listMailboxes() async throws -> [Mailbox] {
        let cmd = (capabilities.contains("LIST-EXTENDED") && supportsSpecialUse)
            ? #"LIST "" "*" RETURN (SPECIAL-USE)"#
            : #"LIST "" "*""#
        let responses: [[IMAPValue]]
        do {
            responses = try await command(cmd).untagged
        } catch IMAPError.refused {
            responses = try await command(#"LIST "" "*""#).untagged
        }
        return Self.parseMailboxes(responses)
    }

    public static func parseMailboxes(_ responses: [[IMAPValue]]) -> [Mailbox] {
        var result: [Mailbox] = []
        var seen = Set<String>()
        for response in responses {
            guard response.count >= 4, response[0].atom?.uppercased() == "LIST",
                case .list(let attrs) = response[1],
                let rawName = response[3].text, !rawName.isEmpty
            else { continue }
            let key = rawName.caseInsensitiveCompare("INBOX") == .orderedSame ? "INBOX" : rawName
            guard seen.insert(key).inserted else { continue }
            let delimiter = response[2].text
            let attributes = Set(attrs.compactMap(\.atom).map { $0.lowercased() })
            let isSelectable = !attributes.contains("\\noselect") && !attributes.contains("\\nonexistent")
            let role: String?
            if rawName.caseInsensitiveCompare("INBOX") == .orderedSame {
                role = "inbox"
            } else if attributes.contains("\\sent") {
                role = "sent"
            } else if attributes.contains("\\drafts") {
                role = "drafts"
            } else if attributes.contains("\\junk") {
                role = "junk"
            } else if attributes.contains("\\trash") {
                role = "trash"
            } else if attributes.contains("\\archive") {
                role = "archive"
            } else if attributes.contains("\\all") {
                role = "all"
            } else {
                role = nil
            }
            let decoded = IMAPCodec.decodeModifiedUTF7(rawName)
            result.append(Mailbox(
                rawName: rawName, name: decoded, delimiter: delimiter, attributes: attributes,
                role: role, isSelectable: isSelectable))
        }
        return result
    }

    /// Queries STATUS for a mailbox without selecting it.
    public func status(_ rawName: String) async throws -> FolderStatus {
        var items = ["MESSAGES", "UNSEEN", "UIDVALIDITY", "UIDNEXT"]
        if supportsCondstore { items.append("HIGHESTMODSEQ") }
        let res = try await command("STATUS \(IMAPCodec.quoted(rawName)) (\(items.joined(separator: " ")))")
        return Self.parseStatus(res.untagged)
    }

    public static func parseStatus(_ responses: [[IMAPValue]]) -> FolderStatus {
        var status = FolderStatus()
        for response in responses {
            guard response.count >= 3, response[0].atom?.uppercased() == "STATUS",
                case .list(let items) = response[2]
            else { continue }
            var i = 0
            while i + 1 < items.count {
                let key = items[i].atom?.uppercased()
                let value = items[i + 1].atom
                switch key {
                case "MESSAGES": status.messages = value.flatMap(Int.init)
                case "UNSEEN": status.unseen = value.flatMap(Int.init)
                case "UIDVALIDITY": status.uidValidity = value.flatMap(UInt32.init)
                case "UIDNEXT": status.uidNext = value.flatMap(UInt32.init)
                case "HIGHESTMODSEQ": status.highestModSeq = value.flatMap(UInt64.init)
                default: break
                }
                i += 2
            }
        }
        return status
    }

    /// Opens a mailbox read-only (`EXAMINE`) or read-write (`SELECT`), with `QRESYNC` or `CONDSTORE` if supported.
    public func open(_ rawName: String, readOnly: Bool) async throws -> OpenedMailbox {
        try await open(rawName, readOnly: readOnly, qresync: nil)
    }

    /// Opens a mailbox with optional RFC 7162 `QRESYNC (uidValidity highestModSeq)` to receive `VANISHED`
    /// and changed-flag `FETCH` responses inline without scanning all UIDs.
    public func open(
        _ rawName: String, readOnly: Bool, qresync: (uidValidity: UInt32, highestModSeq: UInt64)?
    ) async throws -> OpenedMailbox {
        let verb = readOnly ? "EXAMINE" : "SELECT"
        let suffix: String
        if qresyncEnabled, let qresync {
            suffix = " (QRESYNC (\(qresync.uidValidity) \(qresync.highestModSeq)))"
        } else if supportsCondstore {
            suffix = " (CONDSTORE)"
        } else {
            suffix = ""
        }
        let res = try await command("\(verb) \(IMAPCodec.quoted(rawName))\(suffix)")
        var opened = Self.parseOpened(rawName: rawName, readOnly: readOnly, responses: res.all)
        if qresyncEnabled && qresync != nil {
            opened.vanished = IMAPCodec.vanishedUIDs(in: res.untagged)
            opened.changedMessages = Self.parseFetched(res.untagged)
        }
        return opened
    }

    public static func parseOpened(rawName: String, readOnly: Bool, responses: [[IMAPValue]]) -> OpenedMailbox {
        var opened = OpenedMailbox(rawName: rawName, readOnly: readOnly)
        for response in responses {
            if response.count >= 2, response[1].atom?.uppercased() == "EXISTS", let n = response[0].atom.flatMap(Int.init) {
                opened.exists = n
            }
        }
        for code in IMAPCodec.responseCodes(in: responses) where code.count >= 2 {
            switch code[0].uppercased() {
            case "UIDVALIDITY": opened.uidValidity = UInt32(code[1])
            case "UIDNEXT": opened.uidNext = UInt32(code[1])
            case "HIGHESTMODSEQ": opened.highestModSeq = UInt64(code[1])
            default: break
            }
        }
        return opened
    }

    public func createMailbox(_ rawName: String) async throws {
        _ = try await command("CREATE \(IMAPCodec.quoted(rawName))")
    }

    public func renameMailbox(_ oldRawName: String, to newRawName: String) async throws {
        _ = try await command("RENAME \(IMAPCodec.quoted(oldRawName)) \(IMAPCodec.quoted(newRawName))")
    }

    public func deleteMailbox(_ rawName: String) async throws {
        _ = try await command("DELETE \(IMAPCodec.quoted(rawName))")
    }

    // MARK: Search & Fetch

    /// Returns matching UIDs in the currently open mailbox.
    public func search(_ criteria: String) async throws -> [UInt32] {
        IMAPCodec.searchResults(try await command("UID SEARCH \(criteria)").untagged)
    }

    /// Fetches headers, flags, dates, sizes (and RFC 8474 EMAILID/THREADID when supported) for the given UIDs.
    public func fetchHeaders(_ uids: [UInt32], headerFields: [String]) async throws -> [FetchedMessage] {
        guard !uids.isEmpty else { return [] }
        var items = ["UID", "FLAGS", "INTERNALDATE", "RFC822.SIZE"]
        if supportsObjectID { items += ["EMAILID", "THREADID"] }
        items.append("BODY.PEEK[HEADER.FIELDS (\(headerFields.joined(separator: " ")))]")
        let res = try await command("UID FETCH \(IMAPCodec.uidSet(uids)) (\(items.joined(separator: " ")))")
        return Self.parseFetched(res.untagged)
    }

    /// Fetches full raw messages (`BODY.PEEK[]`) and metadata for the given UIDs.
    public func fetchRaw(_ uids: [UInt32]) async throws -> [FetchedMessage] {
        guard !uids.isEmpty else { return [] }
        var items = ["UID", "FLAGS", "INTERNALDATE", "RFC822.SIZE"]
        if supportsObjectID { items += ["EMAILID", "THREADID"] }
        items.append("BODY.PEEK[]")
        let res = try await command("UID FETCH \(IMAPCodec.uidSet(uids)) (\(items.joined(separator: " ")))")
        return Self.parseFetched(res.untagged)
    }

    /// Fetches UIDs and flags (and EMAILID if supported), optionally filtered by CONDSTORE `CHANGEDSINCE`.
    public func fetchFlags(uidSet: String = "1:*", changedSince: UInt64? = nil) async throws -> [FetchedMessage] {
        var items = ["UID", "FLAGS"]
        if supportsObjectID { items.append("EMAILID") }
        let modifier = (supportsCondstore && changedSince != nil) ? " (CHANGEDSINCE \(changedSince!))" : ""
        let res = try await command("UID FETCH \(uidSet) (\(items.joined(separator: " ")))\(modifier)")
        return Self.parseFetched(res.untagged)
    }

    public static func parseFetched(_ responses: [[IMAPValue]]) -> [FetchedMessage] {
        responses.compactMap { response -> FetchedMessage? in
            guard let fields = IMAPCodec.fetchFields(response),
                let uid = fields["UID"]?.atom.flatMap(UInt32.init)
            else { return nil }
            let flags: Set<String> = {
                guard case .list(let values)? = fields["FLAGS"] else { return [] }
                return Set(values.compactMap(\.atom))
            }()
            let emailId = objectID(from: fields["EMAILID"])
            let threadId = objectID(from: fields["THREADID"])
            let headerData = fields.first(where: { $0.key.hasPrefix("BODY[HEADER") })?.value.data
            let raw = fields["BODY[]"]?.data
            return FetchedMessage(
                uid: uid, flags: flags,
                internalDate: fields["INTERNALDATE"]?.text.flatMap(IMAPCodec.internalDate),
                size: fields["RFC822.SIZE"]?.atom.flatMap(Int.init),
                emailId: emailId, threadId: threadId, headerData: headerData, raw: raw)
        }
    }

    private static func objectID(from value: IMAPValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .list(let items): return items.first?.text
        case .atom, .string: return value.text
        }
    }

    // MARK: Mutations

    public func store(_ uids: [UInt32], flags: [String], add: Bool) async throws {
        guard !uids.isEmpty, !flags.isEmpty else { return }
        _ = try await command("UID STORE \(IMAPCodec.uidSet(uids)) \(add ? "+" : "-")FLAGS.SILENT (\(flags.joined(separator: " ")))")
    }

    /// Moves UIDs to `destinationRawName`, using RFC 6851 `UID MOVE` when supported, else `COPY` + `\Deleted` + `EXPUNGE`.
    @discardableResult
    public func move(_ uids: [UInt32], to destinationRawName: String) async throws -> CopyResult? {
        guard !uids.isEmpty else { return nil }
        let set = IMAPCodec.uidSet(uids)
        if supportsMove {
            let res = try await command("UID MOVE \(set) \(IMAPCodec.quoted(destinationRawName))")
            return IMAPCodec.copyUID(in: res.all).map { CopyResult(destUidValidity: $0.uidValidity, uidMap: $0.map) }
        }
        let copied = try await copy(uids, to: destinationRawName)
        try await expunge(uids)
        return copied
    }

    @discardableResult
    public func copy(_ uids: [UInt32], to destinationRawName: String) async throws -> CopyResult? {
        guard !uids.isEmpty else { return nil }
        let res = try await command("UID COPY \(IMAPCodec.uidSet(uids)) \(IMAPCodec.quoted(destinationRawName))")
        return IMAPCodec.copyUID(in: res.all).map { CopyResult(destUidValidity: $0.uidValidity, uidMap: $0.map) }
    }

    /// Marks the given UIDs `\Deleted` and expunges them (`UID EXPUNGE` if UIDPLUS, else `EXPUNGE`).
    public func expunge(_ uids: [UInt32]) async throws {
        guard !uids.isEmpty else { return }
        let set = IMAPCodec.uidSet(uids)
        _ = try await command("UID STORE \(set) +FLAGS.SILENT (\\Deleted)")
        if supportsUIDPlus {
            _ = try await command("UID EXPUNGE \(set)")
        } else {
            _ = try await command("EXPUNGE")
        }
    }

    /// Appends a raw RFC 5322 message to a mailbox, returning `APPENDUID` if the server supports `UIDPLUS`.
    @discardableResult
    public func append(
        _ raw: Data, to rawMailbox: String, flags: [String] = [], date: Date? = nil
    ) async throws -> AppendResult? {
        guard let connection else { throw IMAPError.closed }
        let tag = nextTag()
        var parts = ["APPEND", IMAPCodec.quoted(rawMailbox)]
        if !flags.isEmpty { parts.append("(\(flags.joined(separator: " ")))") }
        if let date { parts.append(IMAPCodec.quoted(IMAPCodec.formatInternalDate(date))) }
        parts.append("{\(raw.count)}")
        try await connection.send(Data("\(tag) \(parts.joined(separator: " "))\r\n".utf8))
        var all: [[IMAPValue]] = []
        var sentBody = false
        while true {
            let response = try await connection.readResponse()
            guard let first = response.first?.atom else { continue }
            if first == "+" {
                guard !sentBody else { continue }
                sentBody = true
                var payload = Data(capacity: raw.count + 2)
                payload.append(raw)
                payload.append(contentsOf: [0x0D, 0x0A])
                try await connection.send(payload)
            } else if first == "*" {
                all.append(Array(response.dropFirst()))
            } else if first == tag {
                all.append(Array(response.dropFirst()))
                let status = response.count > 1 ? response[1].atom?.uppercased() : nil
                guard status == "OK" else {
                    throw IMAPError.refused(response.dropFirst(2).compactMap(\.text).joined(separator: " "))
                }
                return IMAPCodec.appendUID(in: all).map { AppendResult(uidValidity: $0.uidValidity, uid: $0.uid) }
            }
        }
    }

    // MARK: IDLE

    /// Waits for changes in the currently open mailbox (RFC 2177 IDLE) for up to `durationSeconds`.
    public func idle(for durationSeconds: Double, timeout: Double = 20, onChange: @Sendable () -> Void) async throws {
        guard let connection else { throw IMAPError.closed }
        let tag = nextTag()
        try await connection.send(Data("\(tag) IDLE\r\n".utf8))
        while true {
            let response = try await connection.readResponse(timeout: timeout)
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
            let response = try await connection.readResponse(timeout: wait)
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

    private struct CommandResult {
        var untagged: [[IMAPValue]]
        var tagged: [IMAPValue]
        var all: [[IMAPValue]] { untagged + [tagged] }
    }

    private func nextTag() -> String {
        tag += 1
        return "i\(tag)"
    }

    private func command(_ text: String, onContinuation: Data? = nil) async throws -> CommandResult {
        guard let connection else { throw IMAPError.closed }
        let tag = nextTag()
        try await connection.send(Data("\(tag) \(text)\r\n".utf8))
        var untagged: [[IMAPValue]] = []
        while true {
            let response = try await connection.readResponse()
            guard let first = response.first?.atom else { continue }
            if first == "*" {
                untagged.append(Array(response.dropFirst()))
            } else if first == "+" {
                try await connection.send(onContinuation ?? Data("\r\n".utf8))
            } else if first == tag {
                let status = response.count > 1 ? response[1].atom?.uppercased() : nil
                guard status == "OK" else {
                    throw IMAPError.refused(response.dropFirst(2).compactMap(\.text).joined(separator: " "))
                }
                return CommandResult(untagged: untagged, tagged: Array(response.dropFirst()))
            }
        }
    }
}

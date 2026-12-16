import Foundation
import GRDB

public struct AccountRecord: Codable, FetchableRecord, PersistableRecord, Sendable, Identifiable, Hashable {
    public static let databaseTableName = "account"

    public enum AuthKind: String, Codable, Sendable { case basic, bearer }

    /// `kind` of a JMAP account (the default).
    public static let jmapKind = "jmap"
    /// `kind` of a Gmail account (signed in with Google; its keychain secret is the refresh token).
    public static let gmailKind = "gmail"
    /// `kind` of an Outlook / Microsoft 365 account (signed in with Microsoft Graph; keychain secret is refresh token).
    public static let outlookKind = "outlook"
    /// `kind` of an IMAP + SMTP account (Yahoo, AOL, iCloud, and standard IMAP servers).
    public static let imapKind = "imap"

    public var isJMAP: Bool { kind == Self.jmapKind }
    public var isGmail: Bool { kind == Self.gmailKind }
    public var isOutlookGraph: Bool { kind == Self.outlookKind }
    public var isIMAP: Bool { kind == Self.imapKind }
    public var isYahoo: Bool { isIMAP && imapConfig?.isYahoo == true }
    public var isAOL: Bool { isIMAP && imapConfig?.isAOL == true }
    public var isOutlook: Bool { isOutlookGraph || (isIMAP && imapConfig?.isOutlook == true) }
    public var isICloud: Bool { isIMAP && imapConfig?.isICloud == true }
    public var isYandex: Bool { isIMAP && imapConfig?.isYandex == true }
    public var usesYahooOAuth: Bool { (isYahoo || isAOL) && authKind == .bearer }
    public var usesOutlookOAuth: Bool { isOutlook && authKind == .bearer }

    /// User-facing account type label ("JMAP", "Gmail", "Yahoo", "AOL", "Outlook", "iCloud", "Yandex", "IMAP").
    public var displayKind: String {
        if isGmail { return "Gmail" }
        if isYahoo { return "Yahoo" }
        if isAOL { return "AOL" }
        if isOutlook { return "Outlook" }
        if isICloud { return "iCloud" }
        if isYandex { return "Yandex" }
        if isIMAP { return "IMAP" }
        return "JMAP"
    }

    /// Parsed IMAP + SMTP server configuration for an IMAP account.
    public var imapConfig: IMAPAccountConfig? {
        guard isIMAP else { return nil }
        return IMAPAccountConfig(sessionURL: sessionURL)
    }

    public var id: String
    public var name: String
    public var kind: String
    public var sessionURL: String
    public var username: String
    public var authKind: AuthKind
    public var remoteAccountId: String?
    public var sortOrder: Int
    public var isEnabled: Bool
    /// The sender name for this account's mail, where the server's identity has none.
    public var fullName: String
    /// The user's own addresses on this account, comma-separated (besides the server's identities).
    public var emailAddresses: String

    public init(
        id: String = UUID().uuidString, name: String, kind: String = "jmap", sessionURL: String,
        username: String, authKind: AuthKind, remoteAccountId: String? = nil, sortOrder: Int = 0,
        isEnabled: Bool = true, fullName: String = "", emailAddresses: String = ""
    ) {
        self.fullName = fullName
        self.emailAddresses = emailAddresses
        self.id = id
        self.name = name
        self.kind = kind
        self.sessionURL = sessionURL
        self.username = username
        self.authKind = authKind
        self.remoteAccountId = remoteAccountId
        self.sortOrder = sortOrder
        self.isEnabled = isEnabled
    }

    /// The accounts' order everywhere: by description (`name`), A to Z as Finder sorts names (case
    /// ignored, numbers by value).
    public static func ordered(_ a: AccountRecord, _ b: AccountRecord) -> Bool {
        switch a.name.localizedStandardCompare(b.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: a.id < b.id
        }
    }
}

extension AccountRecord {
    /// The addresses in an Email Address(es) field with their names, each once, in order. Takes plain
    /// addresses, `<address>` and `Name <address>` (as MailMate does), separated by commas or semicolons;
    /// plain addresses may also be separated by spaces. Addresses are lowercased.
    public static func namedAddresses(in text: String) -> [(name: String?, email: String)] {
        let pattern = #"[A-Za-z0-9._%+'\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)+"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var seen = Set<String>()
        var result: [(name: String?, email: String)] = []
        // Split at commas and semicolons outside quotes ("Sales, EU" <s@x.com> is one entry).
        var pieces: [String] = [], current = "", quoted = false
        for ch in text {
            if ch == "\"" { quoted.toggle() }
            if !quoted && (ch == "," || ch == ";") {
                pieces.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        pieces.append(current)
        for piece in pieces {
            let matches = regex.matches(in: piece, range: NSRange(piece.startIndex..., in: piece))
            for match in matches {
                guard let range = Range(match.range, in: piece) else { continue }
                let email = piece[range].lowercased()
                guard seen.insert(email).inserted else { continue }
                // "Name <address>": the text before "<", unquoted.
                var name: String?
                if matches.count == 1, let open = piece.firstIndex(of: "<"), open <= range.lowerBound {
                    let before = piece[..<open].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\"")))
                    name = before.isEmpty ? nil : before
                }
                result.append((name, email))
            }
        }
        return result
    }

    public static func addresses(in text: String) -> [String] { namedAddresses(in: text).map(\.email) }

    /// This account's own addresses from its settings.
    public var addressList: [String] { Self.addresses(in: emailAddresses) }
}

/// IMAP + SMTP server configuration stored in an IMAP account's `sessionURL`.
public struct IMAPAccountConfig: Sendable, Hashable {
    public enum Security: String, Codable, Sendable, Hashable {
        case tls
        case startTLS = "starttls"
        case none

        public var defaultIMAPPort: Int {
            switch self {
            case .tls: 993
            case .startTLS, .none: 143
            }
        }

        public var defaultSMTPPort: Int {
            switch self {
            case .tls: 465
            case .startTLS: 587
            case .none: 25
            }
        }
    }

    /// Named mail provider preset so customizing host/port/security still preserves provider identity
    /// (OAuth token flow, sent-mail behavior, sidebar icon, and account type).
    public enum Provider: String, Codable, Sendable, Hashable {
        case yahoo
        case aol
        case outlook
        case icloud
        case yandex
    }

    public var imapHost: String
    public var imapPort: Int
    public var imapSecurity: Security
    public var smtpHost: String
    public var smtpPort: Int
    public var smtpSecurity: Security
    public var provider: Provider?

    public var imapTLS: Bool { imapSecurity != .none }
    public var smtpTLS: Bool { smtpSecurity != .none }

    public init(
        imapHost: String, imapPort: Int = 993, imapSecurity: Security = .tls,
        smtpHost: String, smtpPort: Int = 465, smtpSecurity: Security = .tls,
        provider: Provider? = nil
    ) {
        self.imapHost = imapHost
        self.imapPort = imapPort
        self.imapSecurity = imapSecurity
        self.smtpHost = smtpHost
        self.smtpPort = smtpPort
        self.smtpSecurity = smtpSecurity
        self.provider = provider
    }

    public init(
        imapHost: String, imapPort: Int = 993, imapTLS: Bool,
        smtpHost: String, smtpPort: Int = 465, smtpTLS: Bool,
        provider: Provider? = nil
    ) {
        self.init(
            imapHost: imapHost, imapPort: imapPort,
            imapSecurity: imapTLS ? (imapPort == 143 ? .startTLS : .tls) : .none,
            smtpHost: smtpHost, smtpPort: smtpPort,
            smtpSecurity: smtpTLS ? (smtpPort == 587 ? .startTLS : .tls) : .none,
            provider: provider)
    }

    public static let yahoo = IMAPAccountConfig(
        imapHost: "imap.mail.yahoo.com", imapPort: 993, imapSecurity: .tls,
        smtpHost: "smtp.mail.yahoo.com", smtpPort: 465, smtpSecurity: .tls,
        provider: .yahoo)

    public static let aol = IMAPAccountConfig(
        imapHost: "imap.aol.com", imapPort: 993, imapSecurity: .tls,
        smtpHost: "smtp.aol.com", smtpPort: 465, smtpSecurity: .tls,
        provider: .aol)

    public static let outlook = IMAPAccountConfig(
        imapHost: "outlook.office365.com", imapPort: 993, imapSecurity: .tls,
        smtpHost: "smtp.office365.com", smtpPort: 587, smtpSecurity: .startTLS,
        provider: .outlook)

    public static let iCloud = IMAPAccountConfig(
        imapHost: "imap.mail.me.com", imapPort: 993, imapSecurity: .tls,
        smtpHost: "smtp.mail.me.com", smtpPort: 587, smtpSecurity: .startTLS,
        provider: .icloud)

    public static let yandex = IMAPAccountConfig(
        imapHost: "imap.yandex.com", imapPort: 993, imapSecurity: .tls,
        smtpHost: "smtp.yandex.com", smtpPort: 465, smtpSecurity: .tls,
        provider: .yandex)

    /// Compares host, port, and security for both IMAP and SMTP, ignoring `provider`.
    public func hasSameEndpoints(as other: IMAPAccountConfig) -> Bool {
        imapHost.lowercased() == other.imapHost.lowercased()
            && imapPort == other.imapPort
            && imapSecurity == other.imapSecurity
            && smtpHost.lowercased() == other.smtpHost.lowercased()
            && smtpPort == other.smtpPort
            && smtpSecurity == other.smtpSecurity
    }

    public var isYahoo: Bool {
        if let provider { return provider == .yahoo }
        let host = imapHost.lowercased()
        return host == "yahoo.com" || host.hasSuffix(".yahoo.com")
    }

    public var isAOL: Bool {
        if let provider { return provider == .aol }
        let host = imapHost.lowercased()
        return host == "aol.com" || host.hasSuffix(".aol.com")
    }

    public var isOutlook: Bool {
        if let provider { return provider == .outlook }
        let host = imapHost.lowercased()
        return host == "outlook.office365.com" || host == "imap-mail.outlook.com" || host.hasSuffix(".office365.com")
    }

    public var isICloud: Bool {
        if let provider { return provider == .icloud }
        let host = imapHost.lowercased()
        return host == "imap.mail.me.com" || host.hasSuffix(".mail.me.com") || host.hasSuffix(".icloud.com")
    }

    public var isYandex: Bool {
        if let provider { return provider == .yandex }
        let host = imapHost.lowercased()
        return host == "yandex.com" || host.hasSuffix(".yandex.com") || host == "yandex.ru" || host.hasSuffix(".yandex.ru")
    }

    /// Yahoo, AOL, and Yandex SMTP servers automatically save a copy of every sent message into the Sent
    /// folder; appending another copy over IMAP would create duplicates. Outlook, iCloud, and
    /// standard SMTP servers do not auto-save sent mail.
    public var autoSavesSent: Bool { isYahoo || isAOL || isYandex }

    /// Domains hosted on Yahoo Mail (including Yahoo regional domains and legacy brands).
    public static func isYahooDomain(_ domain: String) -> Bool {
        let d = domain.lowercased()
        if ["ymail.com", "rocketmail.com", "myyahoo.com"].contains(d) { return true }
        return d.hasPrefix("yahoo.")
    }

    /// Domains hosted on AOL Mail (including AIM and legacy Verizon Mail).
    public static func isAOLDomain(_ domain: String) -> Bool {
        let d = domain.lowercased()
        if ["aol.com", "aim.com", "verizon.net"].contains(d) { return true }
        return d.hasPrefix("aol.")
    }

    /// Consumer domains hosted on Microsoft Outlook / Hotmail / Live / MSN.
    public static func isOutlookDomain(_ domain: String) -> Bool {
        let d = domain.lowercased()
        if d == "msn.com" { return true }
        return d.hasPrefix("outlook.") || d.hasPrefix("hotmail.") || d.hasPrefix("live.")
    }

    /// Domains hosted on Apple iCloud Mail.
    public static func isICloudDomain(_ domain: String) -> Bool {
        ["icloud.com", "me.com", "mac.com"].contains(domain.lowercased())
    }

    /// Domains hosted on Yandex Mail (including Yandex regional domains, ya.ru, and narod.ru).
    public static func isYandexDomain(_ domain: String) -> Bool {
        let d = domain.lowercased()
        if ["ya.ru", "narod.ru"].contains(d) { return true }
        return d.hasPrefix("yandex.")
    }

    public var sessionURL: URL {
        var c = URLComponents()
        c.scheme = imapSecurity == .tls ? "imaps" : "imap"
        c.host = imapHost
        c.port = imapPort
        var query: [URLQueryItem] = [
            URLQueryItem(name: "smtp", value: "\(smtpHost):\(smtpPort)"),
        ]
        if imapSecurity == .startTLS { query.append(URLQueryItem(name: "imapSecurity", value: "starttls")) }
        switch smtpSecurity {
        case .tls: break
        case .startTLS: query.append(URLQueryItem(name: "smtpSecurity", value: "starttls"))
        case .none: query.append(URLQueryItem(name: "smtpTLS", value: "0"))
        }
        if let provider { query.append(URLQueryItem(name: "provider", value: provider.rawValue)) }
        c.queryItems = query
        return c.url!
    }

    public init?(sessionURL: String) {
        guard let c = URLComponents(string: sessionURL), let host = c.host, !host.isEmpty else { return nil }
        let items = Dictionary(
            (c.queryItems ?? []).compactMap { item in item.value.map { (item.name, $0) } },
            uniquingKeysWith: { _, last in last })
        let imapSecurity: Security
        if let explicit = items["imapSecurity"].flatMap(Security.init(rawValue:)) {
            imapSecurity = explicit
        } else {
            imapSecurity = c.scheme?.lowercased() == "imap" ? .none : .tls
        }
        let imapPort = c.port ?? (imapSecurity == .tls ? 993 : 143)

        var smtpHost = host
        var smtpPort = 465
        var smtpPortExplicit = false
        if let smtp = items["smtp"], !smtp.isEmpty {
            if let colon = smtp.lastIndex(of: ":"), let parsedPort = Int(smtp[smtp.index(after: colon)...]) {
                smtpHost = String(smtp[..<colon])
                smtpPort = parsedPort
                smtpPortExplicit = true
            } else {
                smtpHost = smtp
            }
        } else if host.lowercased() == "imap.mail.yahoo.com" {
            smtpHost = "smtp.mail.yahoo.com"
            smtpPort = 465
        } else if host.lowercased() == "imap.aol.com" {
            smtpHost = "smtp.aol.com"
            smtpPort = 465
        } else if host.lowercased() == "outlook.office365.com" {
            smtpHost = "smtp.office365.com"
            smtpPort = 587
            smtpPortExplicit = true
        } else if host.lowercased() == "imap.mail.me.com" {
            smtpHost = "smtp.mail.me.com"
            smtpPort = 587
            smtpPortExplicit = true
        } else if host.lowercased() == "imap.yandex.com" || host.lowercased() == "imap.yandex.ru" {
            smtpHost = "smtp.yandex.com"
            smtpPort = 465
        }

        let smtpSecurity: Security
        if let explicit = items["smtpSecurity"].flatMap(Security.init(rawValue:)) {
            smtpSecurity = explicit
        } else if items["smtpTLS"] == "0" {
            smtpSecurity = .none
        } else if smtpPort == 587 {
            smtpSecurity = .startTLS
        } else {
            smtpSecurity = .tls
        }
        if !smtpPortExplicit {
            smtpPort = smtpSecurity == .tls ? 465 : 587
        }

        let provider = items["provider"].flatMap(Provider.init(rawValue:))

        self.init(
            imapHost: host, imapPort: imapPort, imapSecurity: imapSecurity,
            smtpHost: smtpHost, smtpPort: smtpPort, smtpSecurity: smtpSecurity,
            provider: provider)
    }
}

/// Maps a stable `message.remoteId` to its current IMAP folder location (`UIDVALIDITY` + `UID`).
public struct IMAPLocation: Sendable, Hashable {
    public var remoteId: String
    public var mailboxRemoteId: String
    public var uidValidity: UInt32
    public var uid: UInt32

    public init(remoteId: String, mailboxRemoteId: String, uidValidity: UInt32, uid: UInt32) {
        self.remoteId = remoteId
        self.mailboxRemoteId = mailboxRemoteId
        self.uidValidity = uidValidity
        self.uid = uid
    }
}

public struct MailboxRecord: Codable, FetchableRecord, Sendable, Hashable {
    public var id: Int64
    public var accountId: String
    public var remoteId: String
    public var parentRemoteId: String?
    public var name: String
    public var role: String?
    public var sortOrder: Int
    public var totalEmails: Int
    public var unreadEmails: Int
    /// The archive by its name only: its server gives it no role (see `MailStore.inferArchive`).
    public var roleInferred: Bool = false
}

public enum AddressRole: Int, Sendable, CaseIterable {
    case from = 0, sender, to, cc, bcc, replyTo
    /// The name of an empty group in To or Cc ("undisclosed-recipients"), stored with an empty email.
    case toGroup, ccGroup
}

/// Protocol-neutral input for upserting a message. JMAP and (later) IMAP sync both map into this.
public struct IncomingMessage: Sendable {
    public struct Address: Sendable {
        public var role: AddressRole
        public var name: String?
        public var email: String

        public init(role: AddressRole, name: String?, email: String) {
            self.role = role
            self.name = name
            self.email = email
        }
    }

    public var remoteId: String
    public var threadId: String
    public var blobId: String
    public var mailboxRemoteIds: [String]
    public var keywords: [String]
    public var size: Int
    public var receivedAt: Date
    public var sentAt: Date?
    /// The sender's time zone (its Date header's offset), in minutes east of UTC.
    public var sentZone: Int?
    public var messageIdHeader: String?
    public var inReplyTo: String?
    /// The References header's Message-IDs, oldest first.
    public var references: [String]
    public var subject: String
    public var preview: String
    public var hasAttachment: Bool
    public var addresses: [Address]

    public init(
        remoteId: String, threadId: String, blobId: String, mailboxRemoteIds: [String], keywords: [String],
        size: Int, receivedAt: Date, sentAt: Date?, messageIdHeader: String?, inReplyTo: String?,
        subject: String, preview: String, hasAttachment: Bool, addresses: [Address], references: [String] = [],
        sentZone: Int? = nil
    ) {
        self.sentZone = sentZone
        self.references = references
        self.remoteId = remoteId
        self.threadId = threadId
        self.blobId = blobId
        self.mailboxRemoteIds = mailboxRemoteIds
        self.keywords = keywords
        self.size = size
        self.receivedAt = receivedAt
        self.sentAt = sentAt
        self.messageIdHeader = messageIdHeader
        self.inReplyTo = inReplyTo
        self.subject = subject
        self.preview = preview
        self.hasAttachment = hasAttachment
        self.addresses = addresses
    }
}

public struct IncomingMailbox: Sendable {
    public var remoteId: String
    public var parentRemoteId: String?
    public var name: String
    public var role: String?
    public var sortOrder: Int
    public var totalEmails: Int
    public var unreadEmails: Int

    public init(
        remoteId: String, parentRemoteId: String?, name: String, role: String?, sortOrder: Int,
        totalEmails: Int, unreadEmails: Int
    ) {
        self.remoteId = remoteId
        self.parentRemoteId = parentRemoteId
        self.name = name
        self.role = role
        self.sortOrder = sortOrder
        self.totalEmails = totalEmails
        self.unreadEmails = unreadEmails
    }
}

/// What a message list shows for one row. Fetched lazily for visible rows only.
public struct MessageRow: FetchableRecord, Sendable {
    public var id: Int64
    public var accountId: String
    public var fromDisplay: String
    public var fromEmail: String
    /// The To recipients, each by name or else address, comma separated.
    public var toDisplay: String
    public var subject: String
    public var receivedAt: Date
    public var isSeen: Bool
    public var isFlagged: Bool
    public var isAnswered: Bool
    public var hasAttachment: Bool
    public var size: Int
    public var mailboxName: String
    public var accountName: String

    public init(row: Row) {
        id = row["id"]
        accountId = row["accountId"]
        fromDisplay = row["fromDisplay"]
        fromEmail = row["fromEmail"]
        toDisplay = row["toDisplay"] ?? ""
        subject = row["subject"]
        receivedAt = Date(timeIntervalSince1970: row["receivedAt"])
        isSeen = row["isSeen"]
        isFlagged = row["isFlagged"]
        isAnswered = row["isAnswered"]
        hasAttachment = row["hasAttachment"]
        size = row["size"]
        mailboxName = row["mailboxName"] ?? ""
        accountName = row["accountName"] ?? ""
    }
}

/// Everything the message view needs besides the body.
/// A sending identity (JMAP Identity) of an account.
public struct IdentityRecord: Sendable, Hashable {
    public var accountId: String
    public var remoteId: String
    public var name: String
    /// Lowercased.
    public var email: String
    /// For an address from the account's Email Address(es) the server has no identity for: the identity
    /// (`remoteId`) whose address the server sends as (the envelope sender), while `email` is the From.
    public var envelopeEmail: String?

    public init(accountId: String, remoteId: String, name: String, email: String, envelopeEmail: String? = nil) {
        self.accountId = accountId
        self.remoteId = remoteId
        self.name = name
        self.email = email
        self.envelopeEmail = envelopeEmail
    }
}

/// A signature (MailMate's Settings › Signatures): kept on this Mac, or a sending identity's own, kept
/// on its server (a JMAP Identity's signature, Gmail's Send mail as signature).
public struct SignatureRecord: Sendable, Hashable {
    /// Where a server's signature is kept: the identity it belongs to.
    public struct Server: Sendable, Hashable {
        public var accountId: String
        public var identityId: String
        /// The identity's address, lowercased.
        public var email: String

        public init(accountId: String, identityId: String, email: String) {
            self.accountId = accountId
            self.identityId = identityId
            self.email = email
        }
    }

    public var id: String
    public var name: String
    public var text: String
    /// Its HTML variant, if it has one: sent in the message's HTML part in place of the text.
    public var html: String?
    /// The From addresses it's for, as MailMate's Address(es) take them: comma-separated addresses, `*`
    /// for any characters, optionally in braces ("{a@x.com,b@x.com}"); empty: every address.
    public var addresses: String
    /// Set for a server's signature (nil: kept on this Mac).
    public var server: Server?

    public init(id: String, name: String, text: String, html: String? = nil, addresses: String = "", server: Server? = nil) {
        self.id = id
        self.name = name
        self.text = text
        self.html = html
        self.addresses = addresses
        self.server = server
    }

    /// Whether it may be used to send from `address`: a server's only from its identity's address.
    public func isFor(_ address: String) -> Bool {
        let address = address.lowercased()
        if let server { return server.email == address }
        var globs = addresses.trimmingCharacters(in: .whitespacesAndNewlines)
        if globs.hasPrefix("{") && globs.hasSuffix("}") { globs = String(globs.dropFirst().dropLast()) }
        let patterns = globs.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
        return patterns.isEmpty || patterns.contains { Self.matches(Substring(address), $0[...]) }
    }

    /// `*` for any characters (none too), anything else as itself.
    private static func matches(_ text: Substring, _ pattern: Substring) -> Bool {
        guard let first = pattern.first else { return text.isEmpty }
        if first == "*" {
            let rest = pattern.dropFirst()
            return text.indices.contains { matches(text[$0...], rest) } || matches(text[text.endIndex...], rest)
        }
        return text.first == first && matches(text.dropFirst(), pattern.dropFirst())
    }
}

public struct MessageDetail: Sendable {
    public var id: Int64
    public var accountId: String
    public var remoteId: String
    public var blobId: String
    public var subject: String
    public var receivedAt: Date
    public var sentAt: Date?
    public var addresses: [IncomingMessage.Address]

    public func addresses(_ role: AddressRole) -> [IncomingMessage.Address] { addresses.filter { $0.role == role } }
}

public struct MessageBody: Sendable {
    public var html: String?
    public var text: String?

    public init(html: String?, text: String?) {
        self.html = html
        self.text = text
    }
}

/// A MIME part of a message that can be fetched on its own (an embedded image, an attachment).
public struct MessagePart: Sendable, Hashable {
    public var blobId: String
    public var cid: String?
    public var type: String
    public var name: String?
    public var size: Int?

    public init(blobId: String, cid: String?, type: String, name: String?, size: Int?) {
        self.blobId = blobId
        self.cid = cid
        self.type = type
        self.name = name
        self.size = size
    }

    /// Content-IDs are compared without angle brackets and case-insensitively.
    public static func normalizeCID(_ cid: String) -> String {
        cid.trimmingCharacters(in: CharacterSet(charactersIn: "<> ")).lowercased()
    }
}

/// Which messages a list shows.
public indirect enum MessageScope: Hashable, Sendable {
    /// Everything except Trash and Junk, across all accounts.
    case allMessages
    /// Everything, Junk and Deleted Messages included (MailMate's "All / Junk / Deleted").
    case everything
    /// Unified mailbox by JMAP role ("inbox", "sent", "archive", ...), across all accounts.
    case role(String)
    case flagged
    case mailbox(Int64)
    case account(String)
    /// Submailboxes of Flagged and All Messages: flagged mail in one mailbox or account, and one
    /// account's mail outside Trash and Junk.
    case flaggedInMailbox(Int64)
    case flaggedInAccount(String)
    case allInAccount(String)
    /// A smart mailbox, and its submailboxes: messages with one value of a field, or of one account.
    case smart(Int64)
    case smartValue(Int64, SmartField, String)
    case smartAccount(Int64, String)
    /// With "each account" and a value split both on: one account's messages with that value.
    case smartAccountValue(Int64, String, SmartField, String)
    /// A special mailbox's submailbox for one value of a field (Inbox ▸ Ada Lovelace): the messages
    /// of a scope (the special mailbox, or its submailbox for an account) with that value.
    case value(MessageScope, SmartField, String)
    /// A special mailbox's submailbox (Inbox ▸ Alice): the child's messages, narrowed by the special
    /// mailbox's conditions (by its key).
    case within(String, MessageScope)
    /// These messages (a search result: a message's whole conversation, say). Not saved in settings.
    case messages([Int64])

    /// A stable string form, for settings: "all", "flagged", "role:inbox", "mailbox:42", "account:<id>",
    /// "flagged:mailbox:42", "flagged:account:<id>", "all:account:<id>".
    public var key: String {
        switch self {
        case .allMessages: "all"
        case .everything: "everything"
        case .flagged: "flagged"
        case .role(let role): "role:\(role)"
        case .mailbox(let id): "mailbox:\(id)"
        case .account(let id): "account:\(id)"
        case .flaggedInMailbox(let id): "flagged:mailbox:\(id)"
        case .flaggedInAccount(let id): "flagged:account:\(id)"
        case .allInAccount(let id): "all:account:\(id)"
        case .smart(let id): "smart:\(id)"
        case .smartValue(let id, let field, let value): "smartvalue:\(id):\(field.rawValue):\(value)"
        case .smartAccount(let id, let account): "smartaccount:\(id):\(account)"
        case .smartAccountValue(let id, let account, let field, let value):
            "smartaccountvalue:\(id):\(account):\(field.rawValue):\(value)"
        case .value(let scope, let field, let value): "value:\(field.rawValue)|\(scope.key)|\(value)"
        case .within(let parent, let child): "within:\(parent)|\(child.key)"
        case .messages(let ids): "messages:" + ids.map(String.init).joined(separator: ",")
        }
    }

    public init?(key: String) {
        let parts = key.split(separator: ":", maxSplits: 1).map(String.init)
        switch (parts.first, parts.count) {
        case ("all", 1): self = .allMessages
        case ("everything", 1): self = .everything
        case ("flagged", 1): self = .flagged
        case ("role", 2): self = .role(parts[1])
        case ("mailbox", 2): if let id = Int64(parts[1]) { self = .mailbox(id) } else { return nil }
        case ("account", 2): self = .account(parts[1])
        case ("smart", 2): if let id = Int64(parts[1]) { self = .smart(id) } else { return nil }
        case ("smartvalue", 2):
            let rest = parts[1].split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard rest.count == 3, let id = Int64(rest[0]), !rest[1].isEmpty else { return nil }
            let field = SmartField(rawValue: rest[1])
            self = .smartValue(id, field, rest[2])
        case ("value", 2):  // the scope is a special mailbox's or an account's: its key has no "|"
            let rest = parts[1].split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard rest.count == 3, !rest[0].isEmpty, let scope = MessageScope(key: rest[1]) else { return nil }
            self = .value(scope, SmartField(rawValue: rest[0]), rest[2])
        case ("within", 2):
            let rest = parts[1].split(separator: "|", maxSplits: 1).map(String.init)
            guard rest.count == 2, let child = MessageScope(key: rest[1]) else { return nil }
            self = .within(rest[0], child)
        case ("smartaccountvalue", 2):
            let rest = parts[1].split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard rest.count == 4, let id = Int64(rest[0]), !rest[2].isEmpty else { return nil }
            self = .smartAccountValue(id, rest[1], SmartField(rawValue: rest[2]), rest[3])
        case ("smartaccount", 2):
            let rest = parts[1].split(separator: ":", maxSplits: 1).map(String.init)
            guard rest.count == 2, let id = Int64(rest[0]) else { return nil }
            self = .smartAccount(id, rest[1])
        case ("flagged", 2), ("all", 2):
            let rest = parts[1].split(separator: ":", maxSplits: 1).map(String.init)
            guard rest.count == 2 else { return nil }
            switch (parts[0], rest[0]) {
            case ("flagged", "mailbox"): if let id = Int64(rest[1]) { self = .flaggedInMailbox(id) } else { return nil }
            case ("flagged", "account"): self = .flaggedInAccount(rest[1])
            case ("all", "account"): self = .allInAccount(rest[1])
            default: return nil
            }
        default: return nil
        }
    }
}

/// What a counter counts within a list (MailMate's "Count" choices that apply to received mail).
public enum MessageCount: Hashable, Sendable {
    case all
    case unread
    case flagged
    /// Not answered (no `$answered`), drafts excluded.
    case unreplied
}

public struct MessageSort: Hashable, Sendable {
    public enum Key: String, Sendable {
        case receivedAt, from, to, subject, size, unread, flagged

        /// Newest, unread or flagged first on the first click, as in MailMate; the rest A to Z.
        public var startsDescending: Bool { self == .receivedAt || self == .unread || self == .flagged }
    }
    public var key: Key
    public var ascending: Bool

    public init(key: Key, ascending: Bool) {
        self.key = key
        self.ascending = ascending
    }

    public static let newestFirst = MessageSort(key: .receivedAt, ascending: false)
}

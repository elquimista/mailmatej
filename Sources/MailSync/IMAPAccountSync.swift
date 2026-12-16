import CryptoKit
import Foundation
import IMAPKit
import JMAPKit
import MailStore

/// Minimal IMAP session interface so `IMAPAccountSync` can be tested with a mock server.
public protocol IMAPSession: Sendable {
    var supportsCondstore: Bool { get async }
    var supportsQResync: Bool { get async }
    var supportsMove: Bool { get async }
    var supportsUIDPlus: Bool { get async }
    var supportsObjectID: Bool { get async }
    var supportsIdle: Bool { get async }
    func connect() async throws
    func close() async
    func listMailboxes() async throws -> [IMAPClient.Mailbox]
    func status(_ rawName: String) async throws -> IMAPClient.FolderStatus
    func open(_ rawName: String, readOnly: Bool) async throws -> IMAPClient.OpenedMailbox
    func open(
        _ rawName: String, readOnly: Bool, qresync: (uidValidity: UInt32, highestModSeq: UInt64)?
    ) async throws -> IMAPClient.OpenedMailbox
    func search(_ criteria: String) async throws -> [UInt32]
    func fetchHeaders(_ uids: [UInt32], headerFields: [String]) async throws -> [IMAPClient.FetchedMessage]
    func fetchRaw(_ uids: [UInt32]) async throws -> [IMAPClient.FetchedMessage]
    func fetchFlags(uidSet: String, changedSince: UInt64?) async throws -> [IMAPClient.FetchedMessage]
    func store(_ uids: [UInt32], flags: [String], add: Bool) async throws
    @discardableResult func move(_ uids: [UInt32], to destinationRawName: String) async throws -> IMAPClient.CopyResult?
    @discardableResult func copy(_ uids: [UInt32], to destinationRawName: String) async throws -> IMAPClient.CopyResult?
    func expunge(_ uids: [UInt32]) async throws
    @discardableResult func append(
        _ raw: Data, to rawMailbox: String, flags: [String], date: Date?
    ) async throws -> IMAPClient.AppendResult?
    func createMailbox(_ rawName: String) async throws
    func renameMailbox(_ oldRawName: String, to newRawName: String) async throws
    func deleteMailbox(_ rawName: String) async throws
    func idle(for durationSeconds: Double, timeout: Double, onChange: @Sendable () -> Void) async throws
}

extension IMAPClient: IMAPSession {}

/// Minimal SMTP session interface so `IMAPAccountSync` can be tested with a mock server.
public protocol SMTPSession: Sendable {
    func send(_ message: Data, from mailFrom: String, to recipients: [String]) async throws
}

extension SMTPClient: SMTPSession {}

/// Keeps one IMAP + SMTP account (Yahoo Mail or standard IMAP) in sync with `MailStore`.
public actor IMAPAccountSync {
    public let account: AccountRecord
    public let config: IMAPAccountConfig
    private let store: MailStore
    private let makeIMAP: @Sendable () -> any IMAPSession
    private let makeSMTP: @Sendable () -> any SMTPSession
    /// Present for Yahoo / AOL OAuth accounts so stale access tokens can be invalidated and retried once.
    private let yahooTokens: YahooTokenSource?
    /// Present for Outlook / Microsoft 365 OAuth accounts so stale access tokens can be invalidated and retried once.
    private let outlookTokens: OutlookTokenSource?

    /// Persistent connection reused for sync/mutations (reconnected on drop).
    private var session: (any IMAPSession)?
    /// Download connection pool kept open while full downloads run.
    private var downloadPool: [any IMAPSession] = []
    /// The folder currently EXAMINEd read-only on each `downloadPool` slot, to skip redundant EXAMINE RTTs.
    private var downloadPoolFolders: [Int: String] = [:]
    /// Raw folder list from the last LIST command (before manual role overrides).
    private var rawListedMailboxes: [IMAPClient.Mailbox] = []
    /// Cached folder list and hierarchy delimiter from the last mailbox sync.
    private var knownMailboxes: [IMAPClient.Mailbox] = []
    private var delimiter: String = "/"
    private var lastMailboxSync: Date?
    private var storedMailboxSignature: [String]?
    private var lastIdentitySync: Date?

    static let initialDoneState = "IMAPInitialDone"
    static let folderStatePrefix = "IMAPFolder:"
    static let roleOverridesState = "IMAPRoleOverrides"
    static let mailboxSyncInterval: TimeInterval = 300
    static let headerNames = [
        "From", "Sender", "To", "Cc", "Bcc", "Reply-To", "Subject", "Date",
        "Message-ID", "In-Reply-To", "References", "Content-Type",
    ]
    /// Parallel IMAP connections for bulk raw downloads (matches Gmail's 4; `openDownloadPool`
    /// gracefully uses fewer if a strict server caps concurrent logins).
    static let downloadConnections = 4
    /// Chunk size for IMAP UID FETCH / STORE / MOVE to minimize round-trips without hitting line limits.
    static let fetchHeaderBatch = 250
    static let mutationBatch = 200

    public init(account: AccountRecord, credentials: Credentials, store: MailStore) throws {
        guard let config = account.imapConfig else {
            throw IMAPError.malformed("invalid IMAP account configuration")
        }
        let imapAuth: IMAPAuth
        let smtpAuth: SMTPAuth
        switch credentials {
        case .basic(let username, let password):
            let user = username.isEmpty ? account.username : username
            imapAuth = .password(username: user, password: password)
            smtpAuth = .password(username: user, password: password)
        case .bearer(let token):
            if config.isOutlook {
                imapAuth = .xoauth2(email: account.username, token: token)
                smtpAuth = .xoauth2(email: account.username, token: token)
            } else {
                imapAuth = .oauthBearer(email: account.username, token: token, host: config.imapHost, port: config.imapPort)
                smtpAuth = .oauthBearer(email: account.username, token: token, host: config.smtpHost, port: config.smtpPort)
            }
        }
        let imapSec = Self.transport(config.imapSecurity)
        let smtpSec = Self.transport(config.smtpSecurity)
        self.init(
            account: account, config: config, store: store, yahooTokens: nil, outlookTokens: nil,
            makeIMAP: { IMAPClient(host: config.imapHost, port: config.imapPort, security: imapSec, auth: imapAuth) },
            makeSMTP: { SMTPClient(host: config.smtpHost, port: config.smtpPort, security: smtpSec, auth: smtpAuth) })
    }

    /// Initializes a Yahoo or AOL Mail account authenticated with Yahoo OAuth 2.0 (`OAUTHBEARER`).
    public init(account: AccountRecord, yahooTokens: YahooTokenSource, store: MailStore) throws {
        guard let config = account.imapConfig else {
            throw IMAPError.malformed("invalid IMAP account configuration")
        }
        let email = account.username
        let imapSec = Self.transport(config.imapSecurity)
        let smtpSec = Self.transport(config.smtpSecurity)
        self.init(
            account: account, config: config, store: store, yahooTokens: yahooTokens, outlookTokens: nil,
            makeIMAP: {
                IMAPClient(host: config.imapHost, port: config.imapPort, security: imapSec) {
                    .oauthBearer(email: email, token: try await yahooTokens.accessToken(), host: config.imapHost, port: config.imapPort)
                }
            },
            makeSMTP: {
                SMTPClient(host: config.smtpHost, port: config.smtpPort, security: smtpSec) {
                    .oauthBearer(email: email, token: try await yahooTokens.accessToken(), host: config.smtpHost, port: config.smtpPort)
                }
            })
    }

    /// Initializes an Outlook / Microsoft 365 account authenticated with Microsoft OAuth 2.0 (`XOAUTH2`).
    public init(account: AccountRecord, outlookTokens: OutlookTokenSource, store: MailStore) throws {
        guard let config = account.imapConfig else {
            throw IMAPError.malformed("invalid IMAP account configuration")
        }
        let email = account.username
        let imapSec = Self.transport(config.imapSecurity)
        let smtpSec = Self.transport(config.smtpSecurity)
        self.init(
            account: account, config: config, store: store, yahooTokens: nil, outlookTokens: outlookTokens,
            makeIMAP: {
                IMAPClient(host: config.imapHost, port: config.imapPort, security: imapSec) {
                    .xoauth2(email: email, token: try await outlookTokens.accessToken())
                }
            },
            makeSMTP: {
                SMTPClient(host: config.smtpHost, port: config.smtpPort, security: smtpSec) {
                    .xoauth2(email: email, token: try await outlookTokens.accessToken())
                }
            })
    }

    public static func transport(_ security: IMAPAccountConfig.Security) -> TransportSecurity {
        switch security {
        case .tls: .tls
        case .startTLS: .startTLS
        case .none: .none
        }
    }

    public init(
        account: AccountRecord, config: IMAPAccountConfig, store: MailStore,
        yahooTokens: YahooTokenSource? = nil,
        outlookTokens: OutlookTokenSource? = nil,
        makeIMAP: @escaping @Sendable () -> any IMAPSession,
        makeSMTP: @escaping @Sendable () -> any SMTPSession
    ) {
        self.account = account
        self.config = config
        self.store = store
        self.yahooTokens = yahooTokens
        self.outlookTokens = outlookTokens
        self.makeIMAP = makeIMAP
        self.makeSMTP = makeSMTP
    }

    /// Whether the account has not yet finished its first full metadata sync.
    public func isInitialSync() throws -> Bool {
        try store.syncState(accountId: account.id, type: Self.initialDoneState) == nil
    }

    // MARK: Sync

    /// One sync round: mailboxes, identities, then every selectable folder (newest first, using STATUS +
    /// CONDSTORE where supported so quiet folders require only a single STATUS check).
    @discardableResult
    public func sync(
        progress: @escaping @Sendable (_ downloaded: Int, _ total: Int) async -> Void = { _, _ in }
    ) async throws -> JMAPAccountSync.Result {
        var result = JMAPAccountSync.Result()
        let initial = try isInitialSync()
        if lastIdentitySync.map({ Date().timeIntervalSince($0) > JMAPAccountSync.identityInterval }) ?? true {
            try syncIdentities()
        }
        let folders = try await withSession { imap -> [IMAPClient.Mailbox] in
            if initial || self.knownMailboxes.isEmpty
                || self.lastMailboxSync.map({ Date().timeIntervalSince($0) > Self.mailboxSyncInterval }) ?? true
            {
                let (listed, changed) = try await self.syncMailboxes(on: imap)
                result.mailboxes = changed
                return listed
            }
            return self.knownMailboxes
        }
        let selectable = Self.orderedForSync(folders.filter { $0.isSelectable && $0.role != "all" })
        var possiblyGone = Set<String>()
        var totalEstimated = 0
        var totalDownloaded = 0

        if initial {
            // Estimate total messages across folders for the initial progress bar.
            totalEstimated = try await withSession { imap in
                var sum = 0
                for box in selectable {
                    if let count = (try? await imap.status(box.rawName))?.messages { sum += count }
                }
                return sum
            }
            await progress(0, totalEstimated)
        }

        let estimated = totalEstimated
        for box in selectable {
            try Task.checkCancellation()
            let folderResult = try await withSession { imap in
                try await self.syncFolder(
                    box, on: imap, isInitial: initial,
                    onHeaderBatch: { added in
                        totalDownloaded += added
                        if initial { await progress(totalDownloaded, max(estimated, totalDownloaded)) }
                    })
            }
            result.created += folderResult.created
            result.updated += folderResult.updated
            result.arrived += folderResult.arrived
            possiblyGone.formUnion(folderResult.possiblyGone)
        }

        // Reconcile vanished UIDs AFTER all folders have synced, so an external move across folders
        // (recognized via EMAILID) updates message_mailbox without deleting the message or its blob.
        if !possiblyGone.isEmpty {
            let gone = try store.reconcileIMAPMailboxes(accountId: account.id, remoteIds: Array(possiblyGone))
            if !gone.isEmpty {
                try store.deleteMessages(accountId: account.id, remoteIds: gone)
                result.destroyed += gone.count
            }
        }

        if initial {
            try store.setSyncState("1", accountId: account.id, type: Self.initialDoneState)
        }
        if result.created + result.updated + result.destroyed > 0 || result.mailboxes > 0 {
            try store.recountMailboxes(accountId: account.id)
        }
        return result
    }

    private struct FolderSyncResult {
        var created = 0
        var updated = 0
        var arrived: [String] = []
        var possiblyGone: Set<String> = []
    }

    private struct SavedFolderState: Codable, Equatable {
        var uidValidity: UInt32
        var uidNext: UInt32?
        var highestModSeq: UInt64?
        var messages: Int?
    }

    private func folderStateKey(_ rawName: String) -> String { Self.folderStatePrefix + rawName }

    private func loadFolderState(_ rawName: String) -> SavedFolderState? {
        guard let raw = try? store.syncState(accountId: account.id, type: folderStateKey(rawName)),
            let data = raw.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(SavedFolderState.self, from: data)
    }

    private func saveFolderState(_ rawName: String, _ state: SavedFolderState) throws {
        let json = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        try store.setSyncState(json, accountId: account.id, type: folderStateKey(rawName))
    }

    private func syncFolder(
        _ box: IMAPClient.Mailbox, on imap: any IMAPSession, isInitial: Bool,
        onHeaderBatch: (Int) async -> Void
    ) async throws -> FolderSyncResult {
        var out = FolderSyncResult()
        let saved = loadFolderState(box.rawName)
        let supportsCondstore = await imap.supportsCondstore

        // Fast skip on incremental sync when STATUS says nothing changed in this folder.
        if !isInitial, let saved {
            if let status = try? await imap.status(box.rawName),
                status.uidValidity == saved.uidValidity,
                status.uidNext == saved.uidNext,
                status.messages == saved.messages,
                (!supportsCondstore || status.highestModSeq == saved.highestModSeq)
            {
                return out
            }
        }

        let supportsQResync = await imap.supportsQResync
        let qresyncParam: (uidValidity: UInt32, highestModSeq: UInt64)?
        if !isInitial, supportsQResync, let saved, let modSeq = saved.highestModSeq {
            qresyncParam = (saved.uidValidity, modSeq)
        } else {
            qresyncParam = nil
        }

        let opened = try await imap.open(box.rawName, readOnly: true, qresync: qresyncParam)
        let validity = opened.uidValidity ?? saved?.uidValidity ?? 1
        let validityChanged = saved != nil && saved?.uidValidity != validity
        let usedQResync = qresyncParam != nil && !validityChanged && opened.highestModSeq != nil

        var localLocations = try store.imapLocations(accountId: account.id, mailboxRemoteId: box.rawName)
        if validityChanged {
            out.possiblyGone.formUnion(localLocations.map(\.remoteId))
            try store.clearIMAPLocations(accountId: account.id, mailboxRemoteId: box.rawName)
            localLocations = []
        }

        let localByUID = Dictionary(localLocations.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
        let vanishedUIDs: [UInt32]
        let newUIDs: [UInt32]
        let fullServerUIDs: [UInt32]?

        if opened.exists == 0 {
            vanishedUIDs = localLocations.map(\.uid)
            newUIDs = []
            fullServerUIDs = []
        } else if usedQResync, let saved {
            // QRESYNC fast path: vanished UIDs come from VANISHED (EARLIER), and we only search for
            // UIDs >= saved.uidNext instead of scanning every UID in the folder.
            vanishedUIDs = opened.vanished.filter { localByUID[$0] != nil }
            let prevNext = saved.uidNext ?? ((localByUID.keys.max() ?? 0) + 1)
            if opened.uidNext == nil || opened.uidNext! > prevNext {
                let candidates = try await imap.search("UID \(prevNext):*")
                // RFC 3501: `n:*` always returns the highest UID even if it is < n.
                newUIDs = candidates.filter { $0 >= prevNext && localByUID[$0] == nil }.sorted(by: >)
            } else {
                newUIDs = []
            }
            fullServerUIDs = nil
        } else {
            let serverUIDs = try await imap.search("ALL")
            let serverUIDSet = Set(serverUIDs)
            vanishedUIDs = localLocations.map(\.uid).filter { !serverUIDSet.contains($0) }
            newUIDs = serverUIDs.filter { localByUID[$0] == nil }.sorted(by: >)
            fullServerUIDs = serverUIDs
        }

        // 1. Delete vanished UIDs from this folder.
        if !vanishedUIDs.isEmpty {
            try store.deleteIMAPLocations(accountId: account.id, mailboxRemoteId: box.rawName, uids: vanishedUIDs)
            for uid in vanishedUIDs {
                if let loc = localByUID[uid] { out.possiblyGone.insert(loc.remoteId) }
            }
        }

        // 2. Fetch new UIDs (newest first so the top of the message list fills immediately).
        // For large initial/catch-up syncs (>1 header chunk), pipeline across `downloadPool` (up to 4
        // connections) and keep the pool's examined folder cached for the body-download pass right after.
        let headerChunks = newUIDs.chunked(Self.fetchHeaderBatch).map(Array.init)
        if headerChunks.count > 1, let pool = try? await openDownloadPool(), pool.count > 1 {
            do {
                let activeIndices = Array(0..<min(pool.count, headerChunks.count))
                let toOpen = activeIndices.filter { downloadPoolFolders[$0] != box.rawName }
                if !toOpen.isEmpty {
                    try await withThrowingTaskGroup(of: Int.self) { group in
                        for idx in toOpen {
                            let conn = pool[idx]
                            group.addTask {
                                _ = try await conn.open(box.rawName, readOnly: true)
                                return idx
                            }
                        }
                        for try await idx in group { downloadPoolFolders[idx] = box.rawName }
                    }
                }
                let headerNames = Self.headerNames
                try await withThrowingTaskGroup(of: (Int, Int, [IMAPClient.FetchedMessage]).self) { group in
                    var nextChunk = 0
                    func launch(on idx: Int) {
                        let conn = pool[idx]
                        let chunk = headerChunks[nextChunk]
                        nextChunk += 1
                        group.addTask { (idx, chunk.count, try await conn.fetchHeaders(chunk, headerFields: headerNames)) }
                    }
                    for idx in activeIndices where nextChunk < headerChunks.count { launch(on: idx) }
                    while let (idx, count, fetched) = try await group.next() {
                        try Task.checkCancellation()
                        if nextChunk < headerChunks.count { launch(on: idx) }
                        let stored = try storeFetchedHeaders(
                            fetched, folder: box.rawName, validity: validity, isInitial: isInitial, hadSavedState: saved != nil)
                        out.created += stored.created
                        out.arrived += stored.arrived
                        await onHeaderBatch(count)
                    }
                }
            } catch {
                await closeDownloadPool()
                throw error
            }
        } else {
            for chunk in headerChunks {
                try Task.checkCancellation()
                let fetched = try await imap.fetchHeaders(chunk, headerFields: Self.headerNames)
                let stored = try storeFetchedHeaders(
                    fetched, folder: box.rawName, validity: validity, isInitial: isInitial, hadSavedState: saved != nil)
                out.created += stored.created
                out.arrived += stored.arrived
                await onHeaderBatch(chunk.count)
            }
        }

        // 3. Flag updates for existing UIDs (QRESYNC inline FETCH, CONDSTORE CHANGEDSINCE, or full scan).
        let vanishedSet = Set(vanishedUIDs)
        if !localByUID.isEmpty && !validityChanged && opened.exists > 0 {
            let flagMessages: [IMAPClient.FetchedMessage]
            if usedQResync {
                flagMessages = opened.changedMessages.filter { !vanishedSet.contains($0.uid) }
            } else {
                let changedSince = supportsCondstore ? saved?.highestModSeq : nil
                let shouldCheckFlags = changedSince == nil || opened.highestModSeq == nil || opened.highestModSeq != changedSince
                if !shouldCheckFlags {
                    flagMessages = []
                } else if let changedSince {
                    flagMessages = try await imap.fetchFlags(uidSet: "1:*", changedSince: changedSince)
                } else if let fullServerUIDs {
                    let existingUIDs = fullServerUIDs.filter { localByUID[$0] != nil }
                    flagMessages = existingUIDs.isEmpty ? [] : try await imap.fetchFlags(uidSet: IMAPCodec.uidSet(existingUIDs), changedSince: nil)
                } else {
                    flagMessages = []
                }
            }
            if !flagMessages.isEmpty {
                let matchedRemoteIds = flagMessages.compactMap { localByUID[$0.uid]?.remoteId }
                let current = try store.keywordsAndMailboxes(accountId: account.id, remoteIds: matchedRemoteIds)
                var updates: [String: (keywords: Set<String>, mailboxes: Set<String>)] = [:]
                for msg in flagMessages {
                    guard let loc = localByUID[msg.uid], let have = current[loc.remoteId] else { continue }
                    let want = Set(Self.keywords(from: msg.flags))
                    if want != have.keywords {
                        updates[loc.remoteId] = (want, have.mailboxes)
                    }
                }
                if !updates.isEmpty {
                    try store.setKeywordsAndMailboxes(accountId: account.id, updates)
                    out.updated += updates.count
                }
            }
        }

        try saveFolderState(
            box.rawName,
            SavedFolderState(
                uidValidity: validity, uidNext: opened.uidNext, highestModSeq: opened.highestModSeq,
                messages: fullServerUIDs?.count ?? opened.exists))
        return out
    }

    private func storeFetchedHeaders(
        _ fetched: [IMAPClient.FetchedMessage], folder: String, validity: UInt32, isInitial: Bool, hadSavedState: Bool
    ) throws -> (created: Int, arrived: [String]) {
        guard !fetched.isEmpty else { return (0, []) }
        let remoteIds = fetched.map { Self.remoteId(for: $0, folder: folder, uidValidity: validity) }
        let existingBlobs = try store.blobIDsByRemoteID(accountId: account.id, remoteIds: remoteIds)
        // Also check existing mailbox membership so a message copied/existing in another folder keeps both.
        let existingState = try store.keywordsAndMailboxes(accountId: account.id, remoteIds: remoteIds)
        var incoming: [IncomingMessage] = []
        var locations: [IMAPLocation] = []
        var newlyArrived: [String] = []
        incoming.reserveCapacity(fetched.count)
        locations.reserveCapacity(fetched.count)

        for message in fetched {
            let remoteId = Self.remoteId(for: message, folder: folder, uidValidity: validity)
            let existed = existingBlobs[remoteId] != nil
            let blobId = existingBlobs[remoteId] ?? remoteId
            var mailboxes = existingState[remoteId]?.mailboxes ?? []
            mailboxes.insert(folder)
            if let converted = Self.incoming(
                message, remoteId: remoteId, blobId: blobId, mailboxRemoteIds: Array(mailboxes))
            {
                incoming.append(converted)
                locations.append(IMAPLocation(
                    remoteId: remoteId, mailboxRemoteId: folder, uidValidity: validity, uid: message.uid))
                if !isInitial && !existed && hadSavedState {
                    newlyArrived.append(remoteId)
                }
            }
        }
        if !incoming.isEmpty {
            try store.upsertMessages(accountId: account.id, incoming)
            try store.upsertIMAPLocations(accountId: account.id, locations)
        }
        return (incoming.count, newlyArrived)
    }

    // MARK: Mailboxes & Identities

    private func loadRoleOverrides() -> [String: String] {
        guard let raw = try? store.syncState(accountId: account.id, type: Self.roleOverridesState),
            let data = raw.data(using: .utf8),
            let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded
    }

    private func saveRoleOverrides(_ overrides: [String: String]) throws {
        if overrides.isEmpty {
            try store.setSyncState(nil, accountId: account.id, type: Self.roleOverridesState)
        } else {
            let json = String(decoding: try JSONEncoder().encode(overrides), as: UTF8.self)
            try store.setSyncState(json, accountId: account.id, type: Self.roleOverridesState)
        }
    }

    private func syncMailboxes(on imap: any IMAPSession) async throws -> ([IMAPClient.Mailbox], Int) {
        let listed = try await imap.listMailboxes()
        rawListedMailboxes = listed
        return try applyMailboxList(listed)
    }

    private func applyMailboxList(_ listed: [IMAPClient.Mailbox]) throws -> ([IMAPClient.Mailbox], Int) {
        if let delim = listed.compactMap(\.delimiter).first(where: { !$0.isEmpty }) { delimiter = delim }
        let overrides = loadRoleOverrides()
        let normalized = listed.filter { !isHiddenSystemFolder($0) }.map { box -> IMAPClient.Mailbox in
            var copy = box
            if let override = overrides[box.rawName] {
                copy.role = override.isEmpty ? nil : override
            } else if copy.role == nil {
                copy.role = Self.fallbackRole(for: box)
            }
            return copy
        }
        knownMailboxes = normalized
        lastMailboxSync = Date()

        let counts = try store.mailboxCounts(accountId: account.id)
        let byDecodedPath = Dictionary(normalized.map { ($0.name, $0.rawName) }, uniquingKeysWith: { a, _ in a })
        var incoming: [IncomingMailbox] = []
        for box in normalized where box.isSelectable && box.role != "all" {
            let delim = box.delimiter ?? delimiter
            var parent: String?
            var displayName = box.name
            if !delim.isEmpty, let range = box.name.range(of: delim, options: .backwards) {
                let parentPath = String(box.name[..<range.lowerBound])
                if let parentRaw = byDecodedPath[parentPath] {
                    parent = parentRaw
                    displayName = String(box.name[range.upperBound...])
                }
            }
            if box.role == "inbox" && displayName.caseInsensitiveCompare("INBOX") == .orderedSame {
                displayName = "Inbox"
            }
            let count = counts[box.rawName]
            incoming.append(IncomingMailbox(
                remoteId: box.rawName, parentRemoteId: parent, name: displayName, role: box.role,
                sortOrder: Self.sortOrder(for: box.role),
                totalEmails: count?.total ?? 0, unreadEmails: count?.unread ?? 0))
        }
        let signature = incoming.map { "\($0.remoteId)|\($0.parentRemoteId ?? "")|\($0.name)|\($0.role ?? "")" }.sorted()
        guard signature != storedMailboxSignature else { return (normalized, 0) }
        try store.applyMailboxes(accountId: account.id, upserts: incoming, destroyed: [], replaceAll: true)
        storedMailboxSignature = signature
        return (normalized, incoming.count)
    }

    /// Manually assigns (or clears, with `nil`) a special-use role for a generic IMAP mailbox,
    /// persisted locally so legacy servers without `SPECIAL-USE` still map Drafts, Sent, Archive,
    /// Junk, and Trash accurately.
    public func setMailboxRole(remoteId: String, role: String?) async throws {
        if config.isYahoo || config.isAOL || config.isICloud || config.isOutlook || config.isYandex {
            throw JMAPAccountSync.MailboxRefused(reason: "\(account.displayKind)’s mailboxes keep the type their server gives them.")
        }
        if remoteId.caseInsensitiveCompare("INBOX") == .orderedSame {
            throw JMAPAccountSync.MailboxRefused(reason: "Inbox can’t change its type.")
        }
        var overrides = loadRoleOverrides()
        if let role {
            for existing in try store.mailboxes() where existing.accountId == account.id && existing.role == role && existing.remoteId != remoteId {
                overrides[existing.remoteId] = ""
            }
            for (key, value) in overrides where value == role && key != remoteId {
                overrides[key] = ""
            }
            overrides[remoteId] = role
        } else {
            overrides[remoteId] = ""
        }
        try saveRoleOverrides(overrides)
        storedMailboxSignature = nil
        if !rawListedMailboxes.isEmpty {
            _ = try applyMailboxList(rawListedMailboxes)
        } else {
            _ = try await withSession { imap in try await self.syncMailboxes(on: imap) }
        }
        try store.recountMailboxes(accountId: account.id)
    }

    @discardableResult
    func syncIdentities() throws -> Set<String> {
        var entries: [(remoteId: String, name: String, email: String)] = []
        var seen = Set<String>()
        func add(_ email: String, name: String?) {
            let lower = email.lowercased()
            guard !lower.isEmpty, seen.insert(lower).inserted else { return }
            entries.append((remoteId: lower, name: name ?? account.fullName, email: lower))
        }
        for named in AccountRecord.namedAddresses(in: account.emailAddresses) {
            add(named.email, name: named.name)
        }
        if account.username.contains("@") {
            add(account.username, name: account.fullName)
        }
        try store.replaceIdentities(accountId: account.id, entries)
        lastIdentitySync = Date()
        return seen
    }

    public func ensureIdentities(_ addresses: [String], name: String) async throws -> [(email: String, reason: String)] {
        _ = try syncIdentities()
        return []
    }

    // MARK: Watching (IDLE)

    /// Watches INBOX over IMAP IDLE and calls `onChange` whenever the server announces changes.
    public nonisolated func watch(onChange: @escaping @Sendable () -> Void) async {
        var backoff = 5.0
        while !Task.isCancelled {
            let imap = makeIMAP()
            var authFailed = false
            do {
                try await imap.connect()
                guard await imap.supportsIdle else {
                    await imap.close()
                    return  // server doesn't advertise IDLE; periodic polling handles it
                }
                _ = try await imap.open("INBOX", readOnly: true)
                backoff = 5
                onChange()
                while !Task.isCancelled {
                    try await imap.idle(for: 240, timeout: 20, onChange: onChange)
                }
            } catch IMAPError.signInRefused(let why) {
                if why.localizedCaseInsensitiveContains("authenticated but not connected") {
                    // The OAuth token itself succeeded; Exchange refused the IMAP session (e.g. IMAP disabled).
                    // Back off without invalidating the access token or churning refresh tokens.
                } else if let yahooTokens {
                    await yahooTokens.invalidate()
                } else if let outlookTokens {
                    await outlookTokens.invalidate()
                } else {
                    authFailed = true
                }
            } catch let error as YahooOAuthError where error == .signInExpired {
                authFailed = true
            } catch let error as OutlookOAuthError where error == .signInExpired {
                authFailed = true
            } catch {
                syncLog.notice("IMAP watch for \(self.account.name, privacy: .public) stopped: \(ErrorText.technical(error), privacy: .public)")
            }
            await imap.close()
            guard !Task.isCancelled, !authFailed else { return }
            try? await Task.mmjSleep(for: .seconds(backoff))
            backoff = min(backoff * 2, 300)
        }
    }

    // MARK: Bodies & Full Download

    /// Fetches and stores one message's full raw MIME and parsed body/parts on demand.
    public func fetchBody(messageId: Int64) async throws -> MessageBody {
        guard let detail = try store.detail(id: messageId) else {
            throw IMAPError.malformed("unknown message")
        }
        let raw = try await rawMessage(detail.remoteId, blobId: detail.blobId)
        let (body, parts) = BodyStructure.render(raw: raw, blobId: detail.blobId)
        try store.saveBody(messageId: messageId, body, parts: parts)
        try store.setDownloadState(1, messageIds: [messageId])
        return body
    }

    /// Downloads raw MIME + bodies for newly arrived messages (so rules can inspect body text and parts).
    public func fetchBodies(remoteIds: [String]) async throws {
        guard !remoteIds.isEmpty else { return }
        let idsByRemote = try store.messageIDsByRemoteID(accountId: account.id, remoteIds: remoteIds)
        let locations = try store.imapLocations(accountId: account.id, remoteIds: remoteIds)
        var onePerRemote: [String: IMAPLocation] = [:]
        for loc in locations where onePerRemote[loc.remoteId] == nil { onePerRemote[loc.remoteId] = loc }
        let grouped = Dictionary(grouping: Array(onePerRemote.values), by: \.mailboxRemoteId)
        let blobsByRemote = try store.blobIDsByRemoteID(accountId: account.id, remoteIds: remoteIds)
        let store = self.store
        let accountId = self.account.id
        for (folder, locs) in grouped {
            let byUID = Dictionary(locs.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
            let fetched = try await withSession { imap -> [IMAPClient.FetchedMessage] in
                _ = try await imap.open(folder, readOnly: true)
                return try await imap.fetchRaw(locs.map(\.uid))
            }
            let (bodies, doneIds) = try await Task.detached(priority: .utility) {
                var pendingBodies: [MailStore.PendingBody] = []
                var doneIds: [Int64] = []
                for msg in fetched {
                    guard let loc = byUID[msg.uid], let localId = idsByRemote[loc.remoteId], let raw = msg.raw else { continue }
                    let blobId = blobsByRemote[loc.remoteId] ?? loc.remoteId
                    try store.blobs.write(raw, accountId: accountId, blobId: blobId)
                    let (body, parts) = BodyStructure.render(raw: raw, blobId: blobId)
                    pendingBodies.append(MailStore.PendingBody(messageId: localId, body: body, parts: parts))
                    doneIds.append(localId)
                }
                return (pendingBodies, doneIds)
            }.value
            if !bodies.isEmpty { try await store.saveBodiesAsync(bodies, markDownloaded: true) }
            if !doneIds.isEmpty { try store.setDownloadState(1, messageIds: doneIds) }
        }
    }

    /// Fetches one batch of undownloaded messages (newest first), storing compressed `.eml.gz` and FTS bodies.
    /// Pipelines IMAP `UID FETCH` across up to `downloadConnections` sockets so the next network fetch
    /// starts immediately before local gzip/MIME/SQLite work, and skips redundant `EXAMINE` commands.
    public func downloadNextBatch(
        limit: Int = 400,
        onBatch: @escaping @Sendable () async -> Void = {}
    ) async throws -> JMAPAccountSync.DownloadBatchResult {
        let pending = try store.pendingDownloads(accountId: account.id, limit: limit)
        guard !pending.isEmpty else {
            await closeDownloadPool()
            return .init(processed: 0, failed: 0)
        }
        let locations = try store.imapLocations(accountId: account.id, remoteIds: pending.map(\.remoteId))
        var locationByRemote: [String: IMAPLocation] = [:]
        for loc in locations {
            if locationByRemote[loc.remoteId] == nil { locationByRemote[loc.remoteId] = loc }
        }

        // First handle any messages whose raw .eml is already on disk (just parse body).
        var alreadyOnDisk: [MailStore.PendingDownload] = []
        var missingLocation: [Int64] = []
        var byFolder: [String: [(item: MailStore.PendingDownload, uid: UInt32)]] = [:]
        for item in pending {
            if store.blobs.contains(accountId: account.id, blobId: item.blobId) {
                alreadyOnDisk.append(item)
            } else if let loc = locationByRemote[item.remoteId] {
                byFolder[loc.mailboxRemoteId, default: []].append((item, loc.uid))
            } else {
                missingLocation.append(item.id)
            }
        }

        var done: [Int64] = []
        var failed: [Int64] = missingLocation

        if !alreadyOnDisk.isEmpty {
            let store = self.store
            let accountId = self.account.id
            let bodies = await Task.detached(priority: .utility) {
                alreadyOnDisk.compactMap { item -> MailStore.PendingBody? in
                    guard !item.hasBody, let raw = store.blobs.read(accountId: accountId, blobId: item.blobId) else { return nil }
                    let (body, parts) = BodyStructure.render(raw: raw, blobId: item.blobId)
                    return MailStore.PendingBody(messageId: item.id, body: body, parts: parts)
                }
            }.value
            if !bodies.isEmpty { try await store.saveBodiesAsync(bodies, markDownloaded: true) }
            let alreadyMarked = Set(bodies.map(\.messageId))
            let remaining = alreadyOnDisk.map(\.id).filter { !alreadyMarked.contains($0) }
            if !remaining.isEmpty { try store.setDownloadState(1, messageIds: remaining) }
            done += alreadyOnDisk.map(\.id)
        }

        if !byFolder.isEmpty {
            let pool = try await openDownloadPool()
            let store = self.store
            let accountId = self.account.id
            do {
                let currentFolder = downloadPoolFolders[0]
                let orderedFolders = byFolder.sorted { a, b in
                    if a.key == currentFolder { return true }
                    if b.key == currentFolder { return false }
                    return a.value.count > b.value.count
                }
                for (folder, items) in orderedFolders {
                    let byUID = Dictionary(items.map { ($0.uid, $0.item) }, uniquingKeysWith: { a, _ in a })
                    let batches = Self.sizeBatches(items, size: \.item.size, maxCount: 50, maxBytes: 4_000_000)
                        .map { $0.map(\.uid) }
                    guard !batches.isEmpty else { continue }

                    // Only EXAMINE on connections we will actually use AND that aren't already on this folder.
                    let activeIndices = Array(0..<min(pool.count, batches.count))
                    let toOpen = activeIndices.filter { downloadPoolFolders[$0] != folder }
                    if !toOpen.isEmpty {
                        try await withThrowingTaskGroup(of: Int.self) { group in
                            for idx in toOpen {
                                let imap = pool[idx]
                                group.addTask {
                                    _ = try await imap.open(folder, readOnly: true)
                                    return idx
                                }
                            }
                            for try await idx in group { downloadPoolFolders[idx] = folder }
                        }
                    }

                    // Pipelined fetch loop: kick off the next network fetch on a connection immediately
                    // as soon as its previous fetch returns, before running local gzip/MIME/DB work.
                    try await withThrowingTaskGroup(of: (Int, [UInt32], [IMAPClient.FetchedMessage]).self) { group in
                        var nextBatch = 0
                        func launch(on idx: Int) {
                            let imap = pool[idx]
                            let uids = batches[nextBatch]
                            nextBatch += 1
                            group.addTask { (idx, uids, try await imap.fetchRaw(uids)) }
                        }
                        for idx in activeIndices where nextBatch < batches.count { launch(on: idx) }

                        while let (idx, uids, fetched) = try await group.next() {
                            if nextBatch < batches.count { launch(on: idx) }
                            let (storedIds, pendingBodies, fetchedUIDs) = try await Task.detached(priority: .utility) {
                                var stored: [Int64] = []
                                var bodies: [MailStore.PendingBody] = []
                                var seenUIDs = Set<UInt32>()
                                stored.reserveCapacity(fetched.count)
                                for msg in fetched {
                                    guard let item = byUID[msg.uid], let data = msg.raw else { continue }
                                    seenUIDs.insert(msg.uid)
                                    try store.blobs.write(data, accountId: accountId, blobId: item.blobId)
                                    if !item.hasBody {
                                        let (body, parts) = BodyStructure.render(raw: data, blobId: item.blobId)
                                        bodies.append(MailStore.PendingBody(messageId: item.id, body: body, parts: parts))
                                    }
                                    stored.append(item.id)
                                }
                                return (stored, bodies, seenUIDs)
                            }.value
                            if !pendingBodies.isEmpty {
                                try await store.saveBodiesAsync(pendingBodies, markDownloaded: true)
                            }
                            let markedByBodies = Set(pendingBodies.map(\.messageId))
                            let extraDone = storedIds.filter { !markedByBodies.contains($0) }
                            if !extraDone.isEmpty { try store.setDownloadState(1, messageIds: extraDone) }
                            done += storedIds
                            for uid in uids where !fetchedUIDs.contains(uid) {
                                if let item = byUID[uid] { failed.append(item.id) }
                            }
                            await onBatch()
                        }
                    }
                }
            } catch {
                await closeDownloadPool()
                throw error
            }
        }

        if !failed.isEmpty { try store.setDownloadState(2, messageIds: failed) }
        return .init(processed: pending.count, failed: failed.count)
    }

    public func downloadBlob(blobId: String, type: String, name: String) async throws -> Data {
        guard let dot = blobId.firstIndex(of: ".") else {
            return try await rawMessage(blobId, blobId: blobId)
        }
        if let cached = store.blobs.readPart(accountId: account.id, blobId: blobId) { return cached }
        let messageBlob = String(blobId[..<dot])
        let partId = String(blobId[blobId.index(after: dot)...])
        let raw = try await rawMessage(messageBlob, blobId: messageBlob)
        let store = self.store
        let accountId = self.account.id
        return try await Task.detached(priority: .userInitiated) {
            let root = MIMEPart.parse(raw)
            guard let part = root.find(partId) else {
                throw IMAPError.malformed("the attachment isn’t in the message")
            }
            let content = part.content
            func cacheInline(_ node: MIMEPart) {
                if node.children.isEmpty {
                    if node.header("Content-ID") != nil, !node.partId.isEmpty {
                        let key = "\(messageBlob).\(node.partId)"
                        let data = node.partId == partId ? content : node.content
                        try? store.blobs.writePart(data, accountId: accountId, blobId: key)
                    }
                } else {
                    for child in node.children { cacheInline(child) }
                }
            }
            cacheInline(root)
            return content
        }.value
    }

    private func rawMessage(_ remoteId: String, blobId: String) async throws -> Data {
        if let stored = store.blobs.read(accountId: account.id, blobId: blobId) { return stored }
        guard let loc = try store.imapLocations(accountId: account.id, remoteIds: [remoteId]).first else {
            throw IMAPError.malformed("the message no longer exists on the server")
        }
        let fetched = try await withSession { imap -> Data? in
            _ = try await imap.open(loc.mailboxRemoteId, readOnly: true)
            return try await imap.fetchRaw([loc.uid]).first?.raw
        }
        guard let data = fetched else {
            throw IMAPError.malformed("the message no longer exists on the server")
        }
        try store.blobs.write(data, accountId: account.id, blobId: blobId)
        return data
    }

    // MARK: Mutations

    /// Applies a JMAP-style patch (`keywords/*`, `mailboxIds`, `mailboxIds/*`) over IMAP.
    public func update(remoteIds: [String], patch: [String: JSONValue]) async throws {
        guard !remoteIds.isEmpty else { return }
        var flagsOn: [String] = []
        var flagsOff: [String] = []
        var moveTarget: String?
        var copyTargets: [String] = []
        var removeFolders: [String] = []

        for (key, value) in patch {
            let on = value.boolValue == true
            if key.hasPrefix("keywords/") {
                let keyword = String(key.dropFirst("keywords/".count))
                if let flag = Self.imapFlag(for: keyword) {
                    if on { flagsOn.append(flag) } else { flagsOff.append(flag) }
                }
            } else if key == "mailboxIds" {
                let targets = (value.objectValue ?? [:]).filter { $0.value.boolValue == true }.keys
                moveTarget = targets.first
                copyTargets.append(contentsOf: targets.dropFirst())
            } else if key.hasPrefix("mailboxIds/") {
                let folder = String(key.dropFirst("mailboxIds/".count))
                if on { copyTargets.append(folder) } else { removeFolders.append(folder) }
            }
        }

        let locations = try store.imapLocations(accountId: account.id, remoteIds: remoteIds)
        guard !locations.isEmpty else { return }

        // 1. Flag updates (grouped by folder).
        if !flagsOn.isEmpty || !flagsOff.isEmpty {
            let grouped = Dictionary(grouping: locations, by: \.mailboxRemoteId)
            for (folder, locs) in grouped {
                let uids = locs.map(\.uid)
                try await withSession { imap in
                    _ = try await imap.open(folder, readOnly: false)
                    for chunk in uids.chunked(Self.mutationBatch).map(Array.init) {
                        if !flagsOn.isEmpty { try await imap.store(chunk, flags: flagsOn, add: true) }
                        if !flagsOff.isEmpty { try await imap.store(chunk, flags: flagsOff, add: false) }
                    }
                }
            }
        }

        // 2. Copy to additional target folders (`mailboxIds/<folder>: true`).
        if !copyTargets.isEmpty {
            // Take one source location per remoteId.
            var onePerRemote: [String: IMAPLocation] = [:]
            for loc in locations where onePerRemote[loc.remoteId] == nil { onePerRemote[loc.remoteId] = loc }
            let grouped = Dictionary(grouping: Array(onePerRemote.values), by: \.mailboxRemoteId)
            for target in copyTargets {
                for (sourceFolder, locs) in grouped where sourceFolder != target {
                    try await withSession { imap in
                        _ = try await imap.open(sourceFolder, readOnly: false)
                        for chunk in locs.chunked(Self.mutationBatch).map(Array.init) {
                            let uids = chunk.map(\.uid)
                            if let copied = try await imap.copy(uids, to: target) {
                                let newLocs = chunk.compactMap { loc -> IMAPLocation? in
                                    guard let dstUID = copied.uidMap[loc.uid] else { return nil }
                                    return IMAPLocation(
                                        remoteId: loc.remoteId, mailboxRemoteId: target,
                                        uidValidity: copied.destUidValidity, uid: dstUID)
                                }
                                try self.store.upsertIMAPLocations(accountId: self.account.id, newLocs)
                            }
                        }
                    }
                }
            }
        }

        // 3. Move to target folder (`mailboxIds: {target: true}`).
        if let target = moveTarget {
            let grouped = Dictionary(grouping: locations, by: \.mailboxRemoteId)
            var movedRemotes = Set<String>()
            for (sourceFolder, locs) in grouped where sourceFolder != target {
                try await withSession { imap in
                    _ = try await imap.open(sourceFolder, readOnly: false)
                    for chunk in locs.chunked(Self.mutationBatch).map(Array.init) {
                        let toMove = chunk.filter { !movedRemotes.contains($0.remoteId) }
                        let duplicateCopies = chunk.filter { movedRemotes.contains($0.remoteId) }
                        if !toMove.isEmpty {
                            let uids = toMove.map(\.uid)
                            let moved = try await imap.move(uids, to: target)
                            try self.store.deleteIMAPLocations(
                                accountId: self.account.id, mailboxRemoteId: sourceFolder, uids: uids)
                            if let moved {
                                let newLocs = toMove.compactMap { loc -> IMAPLocation? in
                                    guard let dstUID = moved.uidMap[loc.uid] else { return nil }
                                    return IMAPLocation(
                                        remoteId: loc.remoteId, mailboxRemoteId: target,
                                        uidValidity: moved.destUidValidity, uid: dstUID)
                                }
                                try self.store.upsertIMAPLocations(accountId: self.account.id, newLocs)
                            }
                            movedRemotes.formUnion(toMove.map(\.remoteId))
                        }
                        if !duplicateCopies.isEmpty {
                            let uids = duplicateCopies.map(\.uid)
                            try await imap.expunge(uids)
                            try self.store.deleteIMAPLocations(
                                accountId: self.account.id, mailboxRemoteId: sourceFolder, uids: uids)
                        }
                    }
                }
            }
        }

        // 4. Remove from specific folders (`mailboxIds/<folder>: false`).
        for folder in removeFolders {
            let uids = locations.filter { $0.mailboxRemoteId == folder }.map(\.uid)
            guard !uids.isEmpty else { continue }
            try await withSession { imap in
                _ = try await imap.open(folder, readOnly: false)
                for chunk in uids.chunked(Self.mutationBatch).map(Array.init) {
                    try await imap.expunge(chunk)
                    try self.store.deleteIMAPLocations(accountId: self.account.id, mailboxRemoteId: folder, uids: chunk)
                }
            }
        }
    }

    /// Permanently deletes messages from all IMAP folders where they appear.
    public func destroy(remoteIds: [String]) async throws {
        guard !remoteIds.isEmpty else { return }
        let locations = try store.imapLocations(accountId: account.id, remoteIds: remoteIds)
        let grouped = Dictionary(grouping: locations, by: \.mailboxRemoteId)
        for (folder, locs) in grouped {
            let uids = locs.map(\.uid)
            try await withSession { imap in
                _ = try await imap.open(folder, readOnly: false)
                for chunk in uids.chunked(Self.mutationBatch).map(Array.init) {
                    try await imap.expunge(chunk)
                    try self.store.deleteIMAPLocations(accountId: self.account.id, mailboxRemoteId: folder, uids: chunk)
                }
            }
        }
    }

    /// Re-fetches flags/folders for messages whose queued change was refused.
    public func restore(remoteIds: [String]) async throws {
        guard !remoteIds.isEmpty else { return }
        let locations = try store.imapLocations(accountId: account.id, remoteIds: remoteIds)
        let grouped = Dictionary(grouping: locations, by: \.mailboxRemoteId)
        var updates: [String: (keywords: Set<String>, mailboxes: Set<String>)] = [:]
        var byRemoteBoxes: [String: Set<String>] = [:]
        for loc in locations { byRemoteBoxes[loc.remoteId, default: []].insert(loc.mailboxRemoteId) }
        for (folder, locs) in grouped {
            let fetched = try await withSession { imap -> [IMAPClient.FetchedMessage] in
                _ = try await imap.open(folder, readOnly: true)
                return try await imap.fetchFlags(uidSet: IMAPCodec.uidSet(locs.map(\.uid)), changedSince: nil)
            }
            let byUID = Dictionary(locs.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
            for msg in fetched {
                guard let loc = byUID[msg.uid] else { continue }
                updates[loc.remoteId] = (Set(Self.keywords(from: msg.flags)), byRemoteBoxes[loc.remoteId] ?? [folder])
            }
        }
        if !updates.isEmpty { try store.setKeywordsAndMailboxes(accountId: account.id, updates) }
    }

    // MARK: Mailbox CRUD

    public func createMailbox(
        name: String, role: String?, parentRemoteId: String? = nil, replacing pending: String? = nil
    ) async throws {
        if (config.isYahoo || config.isAOL), let parentRemoteId, isProtectedYahooFolder(parentRemoteId) {
            throw JMAPAccountSync.MailboxRefused(reason: "\(account.displayKind)’s system folders can’t have mailboxes inside them.")
        }
        let encodedName = IMAPCodec.encodeModifiedUTF7(name)
        let rawName = parentRemoteId.map { "\($0)\(delimiter)\(encodedName)" } ?? encodedName
        try await withSession { imap in
            try await imap.createMailbox(rawName)
        }
        if let pending {
            try store.confirmPendingMailbox(accountId: account.id, pendingRemoteId: pending, remoteId: rawName)
        }
        storedMailboxSignature = nil
        _ = try await withSession { imap in try await self.syncMailboxes(on: imap) }
    }

    public func renameMailbox(remoteId: String, to name: String) async throws {
        if isProtectedSystemFolder(remoteId) {
            throw JMAPAccountSync.MailboxRefused(reason: "This system mailbox can’t be renamed.")
        }
        let encodedName = IMAPCodec.encodeModifiedUTF7(name)
        let newRaw: String
        if let range = remoteId.range(of: delimiter, options: .backwards) {
            newRaw = String(remoteId[..<range.upperBound]) + encodedName
        } else {
            newRaw = encodedName
        }
        try await withSession { imap in
            try await imap.renameMailbox(remoteId, to: newRaw)
        }
        try store.renameIMAPLocations(accountId: account.id, from: remoteId, to: newRaw)
        var overrides = loadRoleOverrides()
        if let existing = overrides.removeValue(forKey: remoteId) {
            overrides[newRaw] = existing
            try saveRoleOverrides(overrides)
        }
        storedMailboxSignature = nil
        _ = try await withSession { imap in try await self.syncMailboxes(on: imap) }
    }

    public func deleteMailboxes(remoteIds: [String]) async throws {
        var refused: Error?
        var overrides = loadRoleOverrides()
        var overridesChanged = false
        for remoteId in remoteIds where refused == nil {
            do {
                if isProtectedSystemFolder(remoteId) {
                    throw JMAPAccountSync.MailboxRefused(reason: "This system mailbox can’t be deleted.")
                }
                try await withSession { imap in try await imap.deleteMailbox(remoteId) }
                try store.clearIMAPLocations(accountId: account.id, mailboxRemoteId: remoteId)
                try store.setSyncState(nil, accountId: account.id, type: folderStateKey(remoteId))
                if overrides.removeValue(forKey: remoteId) != nil { overridesChanged = true }
            } catch {
                refused = error
            }
        }
        if overridesChanged { try? saveRoleOverrides(overrides) }
        storedMailboxSignature = nil
        _ = try await withSession { imap in try await self.syncMailboxes(on: imap) }
        if let refused { throw refused }
    }

    public func importMessage(_ raw: Data, mailboxRemoteId: String, keywords: [String], receivedAt: Date) async throws {
        let flags = keywords.compactMap(Self.imapFlag(for:))
        _ = try await withSession { imap in
            try await imap.append(raw, to: mailboxRemoteId, flags: flags, date: receivedAt)
        }
    }

    // MARK: Sending & Drafts

    /// Sends a message via SMTP, appends to Sent only when the provider doesn't auto-save sent mail
    /// (Yahoo's SMTP auto-saves to Sent), and deletes any replaced drafts.
    public func send(_ message: OutgoingMessage, replacingDrafts: [String] = []) async throws {
        let attachments = try await outgoingAttachments(message)
        // Never leak Bcc in headers over SMTP; pass Bcc only in RCPT TO.
        let raw = OutgoingMIME.message(message, attachments: attachments, bcc: false)
        let recipients = (message.to + message.cc + message.bcc).compactMap(\.email).filter { !$0.isEmpty }
        guard !recipients.isEmpty else {
            throw SMTPError.refused(code: 554, "no recipients")
        }
        let mailFrom = message.mailFrom ?? message.from.email ?? account.username
        try await sendOverSMTP(raw, from: mailFrom, to: recipients)

        if !config.autoSavesSent, let sentBox = try store.mailbox(accountId: account.id, role: "sent")?.remoteId {
            do {
                _ = try await withSession { imap in
                    try await imap.append(raw, to: sentBox, flags: ["\\Seen"], date: Date())
                }
            } catch {
                syncLog.error("Sent, but saving copy to Sent failed: \(ErrorText.technical(error), privacy: .public)")
            }
        }

        do {
            try await destroyDrafts(replacingDrafts)
        } catch {
            syncLog.error("Sent, but its drafts stay: \(ErrorText.technical(error), privacy: .public)")
        }
    }

    /// Saves a draft to the account's Drafts folder via IMAP APPEND and removes replaced drafts.
    public func saveDraft(_ message: OutgoingMessage, replacing old: [String]) async throws -> String {
        guard let draftsBox = try store.mailbox(accountId: account.id, role: "drafts")?.remoteId else {
            throw IMAPError.malformed("this account has no Drafts mailbox")
        }
        let attachments = try await outgoingAttachments(message)
        let domain = message.from.email?.split(separator: "@").last.map(String.init) ?? "mailmatej.local"
        let msgId = "\(UUID().uuidString)@\(domain)"
        let raw = OutgoingMIME.message(message, attachments: attachments, bcc: true, asDraft: true, messageId: msgId)

        let appended = try await withSession { imap -> (uidValidity: UInt32, uid: UInt32)? in
            if let res = try await imap.append(raw, to: draftsBox, flags: ["\\Draft", "\\Seen"], date: Date()) {
                return (res.uidValidity, res.uid)
            }
            // Fallback for servers without UIDPLUS: look up the newly appended draft by Message-ID.
            let opened = try await imap.open(draftsBox, readOnly: true)
            let found = try await imap.search("HEADER Message-ID \"<\(msgId)>\"")
            if let uid = found.max() {
                return (opened.uidValidity ?? 1, uid)
            }
            return nil
        }

        let remoteId: String
        if let appended {
            // Check if the server assigns an EMAILID (OBJECTID) so our remoteId matches the next sync.
            let fetchedMeta = try? await withSession { imap -> IMAPClient.FetchedMessage? in
                guard await imap.supportsObjectID else { return nil }
                _ = try await imap.open(draftsBox, readOnly: true)
                return try await imap.fetchFlags(uidSet: "\(appended.uid)", changedSince: nil).first
            }
            if let emailId = fetchedMeta?.emailId {
                remoteId = "e_\(Self.safeToken(emailId))"
            } else {
                remoteId = "u_\(appended.uidValidity)_\(appended.uid)_\(Self.shortHash(draftsBox))"
            }
            let mime = MIMEPart.parse(raw)
            let structure = BodyStructure(mime)
            let (body, parts) = structure.render(blobId: remoteId)
            let pseudo = IMAPClient.FetchedMessage(
                uid: appended.uid, flags: ["\\Draft", "\\Seen"], internalDate: Date(),
                size: raw.count, emailId: fetchedMeta?.emailId, threadId: nil, headerData: raw, raw: raw)
            if let incoming = Self.incoming(
                pseudo, remoteId: remoteId, blobId: remoteId, mailboxRemoteIds: [draftsBox],
                preview: GmailAccountSync.preview(body.text ?? ""), hasAttachment: structure.hasAttachment)
            {
                try store.blobs.write(raw, accountId: account.id, blobId: remoteId)
                try store.upsertMessages(accountId: account.id, [incoming])
                try store.upsertIMAPLocations(accountId: account.id, [
                    IMAPLocation(
                        remoteId: remoteId, mailboxRemoteId: draftsBox,
                        uidValidity: appended.uidValidity, uid: appended.uid),
                ])
                if let localId = try store.messageIDsByRemoteID(accountId: account.id, remoteIds: [remoteId])[remoteId] {
                    try store.saveBody(messageId: localId, body, parts: parts)
                    try store.setDownloadState(1, messageIds: [localId])
                }
            }
        } else {
            remoteId = "draft_\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        }

        do {
            try await destroyDrafts(old)
        } catch {
            syncLog.error("Saved, but the drafts it replaces stay: \(ErrorText.technical(error), privacy: .public)")
        }
        return remoteId
    }

    public func destroyDrafts(_ remoteIds: [String]) async throws {
        guard !remoteIds.isEmpty else { return }
        try await destroy(remoteIds: remoteIds)
        try store.deleteMessages(accountId: account.id, remoteIds: remoteIds)
    }

    public func loadDraft(remoteId: String) async throws -> SavedDraft {
        let data = try await rawMessage(remoteId, blobId: remoteId)
        let raw = MIMEPart.parse(data)
        func addresses(_ name: String) -> [EmailAddress] {
            raw.headers(name).flatMap { MailHeaders.addresses($0).addresses }.map { EmailAddress(name: $0.name, email: $0.email) }
        }
        let (body, parts) = BodyStructure(raw).render(blobId: remoteId)
        var draft = SavedDraft()
        draft.from = addresses("From").first?.email?.lowercased()
        draft.fromName = addresses("From").first?.name
        draft.to = addresses("To")
        draft.cc = addresses("Cc")
        draft.bcc = addresses("Bcc")
        draft.replyTo = addresses("Reply-To")
        draft.subject = MailHeaders.decodeWords(raw.header("Subject") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        draft.text = (body.text ?? body.html.map(JMAPAccountSync.plainText(fromHTML:)) ?? "")
            .replacingOccurrences(of: "\r\n", with: "\n")
        draft.isMarkdown = raw.header(JMAPAccountSync.draftFormatHeader)?.trimmingCharacters(in: .whitespaces).lowercased() == "markdown"
        draft.inReplyTo = MailHeaders.messageIds(raw.header("In-Reply-To"))
        draft.references = MailHeaders.messageIds(raw.header("References"))
        draft.attachments = parts
        return draft
    }

    public func redirect(remoteId: String, to recipients: [String], mailFrom: String) async throws {
        let raw = try await rawMessage(remoteId, blobId: remoteId)
        let domain = mailFrom.split(separator: "@").last.map(String.init) ?? "mailmatej.local"
        let resent = [
            "Resent-From: " + mailFrom,
            "Resent-Date: " + OutgoingMIME.dateText(Date()),
            "Resent-Message-ID: <\(UUID().uuidString)@\(domain)>",
            OutgoingMIME.addressHeader("Resent-To", recipients.map { EmailAddress(name: nil, email: $0) }),
        ].joined(separator: "\r\n") + "\r\n"
        try await sendOverSMTP(Data(resent.utf8) + raw, from: mailFrom, to: recipients)
    }

    private func sendOverSMTP(_ raw: Data, from mailFrom: String, to recipients: [String]) async throws {
        do {
            try await makeSMTP().send(raw, from: mailFrom, to: recipients)
        } catch SMTPError.signInRefused where yahooTokens != nil || outlookTokens != nil {
            await yahooTokens?.invalidate()
            await outlookTokens?.invalidate()
            try await makeSMTP().send(raw, from: mailFrom, to: recipients)
        }
    }

    public func replyHeaders(remoteId: String) async throws -> (inReplyTo: [String], references: [String]) {
        let raw = MIMEPart.parse(try await rawMessage(remoteId, blobId: remoteId))
        let messageId = MailHeaders.messageIds(raw.header("Message-ID"))
        guard !messageId.isEmpty else { return ([], []) }
        return (
            messageId,
            Compose.references(
                messageId: messageId, references: raw.header("References").map(MailHeaders.messageIds),
                inReplyTo: raw.header("In-Reply-To").map(MailHeaders.messageIds))
        )
    }

    private func outgoingAttachments(_ message: OutgoingMessage) async throws -> [OutgoingMIME.Attachment] {
        var attachments: [OutgoingMIME.Attachment] = []
        for part in message.attachments {
            let data = try await downloadBlob(blobId: part.blobId, type: part.type, name: part.name ?? "")
            attachments.append(OutgoingMIME.Attachment(name: part.name, type: part.type, data: data, cid: part.cid))
        }
        return attachments + message.files.map { OutgoingMIME.Attachment(name: $0.name, type: $0.type, data: $0.data, cid: $0.cid) }
    }

    // MARK: Connection management

    public func disconnect() async {
        if let session { await session.close() }
        session = nil
        await closeDownloadPool()
    }

    private func withSession<T: Sendable>(_ work: (any IMAPSession) async throws -> T) async throws -> T {
        if let kept = session {
            do {
                return try await work(kept)
            } catch IMAPError.signInRefused(let why) {
                session = nil
                await kept.close()
                throw IMAPError.signInRefused(why)
            } catch IMAPError.closed {
                session = nil
                await kept.close()
                // Retry once on a fresh connection.
            } catch {
                throw error
            }
        }
        let fresh = makeIMAP()
        do {
            try await fresh.connect()
            let result = try await work(fresh)
            session = fresh
            return result
        } catch IMAPError.signInRefused(let why)
            where (yahooTokens != nil || outlookTokens != nil)
                && !why.localizedCaseInsensitiveContains("authenticated but not connected")
        {
            await fresh.close()
            await yahooTokens?.invalidate()
            await outlookTokens?.invalidate()
            let retried = makeIMAP()
            do {
                try await retried.connect()
                let result = try await work(retried)
                session = retried
                return result
            } catch {
                await retried.close()
                throw error
            }
        } catch {
            await fresh.close()
            throw error
        }
    }

    private func openDownloadPool() async throws -> [any IMAPSession] {
        if !downloadPool.isEmpty { return downloadPool }
        let count = Self.downloadConnections
        let sessions = try await withThrowingTaskGroup(of: (any IMAPSession)?.self) { group in
            for _ in 0..<count {
                group.addTask { [makeIMAP] in
                    let imap = makeIMAP()
                    try await imap.connect()
                    return imap
                }
            }
            var connected: [any IMAPSession] = []
            var firstError: Error?
            while true {
                do {
                    guard let next = try await group.next() else { break }
                    if let next { connected.append(next) }
                } catch {
                    if firstError == nil { firstError = error }
                }
            }
            if connected.isEmpty, let firstError { throw firstError }
            return connected
        }
        downloadPool = sessions
        return sessions
    }

    private func closeDownloadPool() async {
        for imap in downloadPool { await imap.close() }
        downloadPool = []
        downloadPoolFolders = [:]
    }

    // MARK: Conversion & Helpers

    private func isHiddenSystemFolder(_ box: IMAPClient.Mailbox) -> Bool {
        guard config.isYandex else { return false }
        let delim = box.delimiter ?? delimiter
        if !delim.isEmpty, box.name.contains(delim) { return false }
        let lower = box.name.lowercased()
        return lower == "outbox" || lower == "исходящие"
    }

    private func isProtectedSystemFolder(_ rawName: String) -> Bool {
        if rawName.caseInsensitiveCompare("INBOX") == .orderedSame { return true }
        if config.isYahoo || config.isAOL { return isProtectedYahooFolder(rawName) }
        if config.isICloud || config.isOutlook || config.isYandex {
            if let box = knownMailboxes.first(where: { $0.rawName == rawName }), box.role != nil { return true }
        }
        return false
    }

    private func isProtectedYahooFolder(_ rawName: String) -> Bool {
        if let box = knownMailboxes.first(where: { $0.rawName == rawName }), box.role != nil { return true }
        let lower = IMAPCodec.decodeModifiedUTF7(rawName).lowercased()
        return ["inbox", "sent", "draft", "drafts", "trash", "bulk", "bulk mail", "archive"].contains(lower)
    }

    /// Fallback role matching when an IMAP server omits SPECIAL-USE attributes.
    static func fallbackRole(for box: IMAPClient.Mailbox) -> String? {
        // Only infer on top-level folders so a user subfolder named "Archive" isn't hijacked.
        if let delim = box.delimiter, !delim.isEmpty, box.name.contains(delim) { return nil }
        switch box.name.lowercased() {
        case "inbox": return "inbox"
        case "sent", "sent mail", "sent messages", "sent items": return "sent"
        case "draft", "drafts": return "drafts"
        case "bulk", "bulk mail", "spam", "junk", "junk e-mail", "junk mail": return "junk"
        case "trash", "deleted", "deleted items", "deleted messages": return "trash"
        case "archive", "archives": return "archive"
        default: return nil
        }
    }

    static func sortOrder(for role: String?) -> Int {
        switch role {
        case "inbox": 0
        case "drafts": 1
        case "sent": 2
        case "archive": 3
        case "junk": 4
        case "trash": 5
        default: 10
        }
    }

    static func orderedForSync(_ mailboxes: [IMAPClient.Mailbox]) -> [IMAPClient.Mailbox] {
        mailboxes.sorted { a, b in
            let order: (String?) -> Int = { role in
                switch role {
                case "inbox": 0
                case "sent": 1
                case "drafts": 2
                case "archive": 3
                case nil: 4
                case "trash": 5
                case "junk": 6
                default: 7
                }
            }
            let oa = order(a.role), ob = order(b.role)
            return oa != ob ? oa < ob : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func remoteId(for message: IMAPClient.FetchedMessage, folder: String, uidValidity: UInt32) -> String {
        if let emailId = message.emailId, !emailId.isEmpty {
            return "e_\(safeToken(emailId))"
        }
        return "u_\(uidValidity)_\(message.uid)_\(shortHash(folder))"
    }

    static func safeToken(_ text: String) -> String {
        text.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? String($0) : "_" }.joined()
    }

    static func shortHash(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    static func keywords(from flags: Set<String>) -> [String] {
        var result: [String] = []
        for flag in flags {
            switch flag.lowercased() {
            case "\\seen": result.append("$seen")
            case "\\flagged": result.append("$flagged")
            case "\\answered": result.append("$answered")
            case "\\draft": result.append("$draft")
            case "$forwarded": result.append("$forwarded")
            case "\\recent", "\\deleted": break
            default:
                if !flag.hasPrefix("\\") { result.append(flag.lowercased()) }
            }
        }
        return Array(Set(result))
    }

    static func imapFlag(for keyword: String) -> String? {
        switch keyword.lowercased() {
        case "$seen": "\\Seen"
        case "$flagged": "\\Flagged"
        case "$answered": "\\Answered"
        case "$draft": "\\Draft"
        case "$forwarded": "$Forwarded"
        default:
            // Preserve valid IMAP keyword atoms (no spaces or special chars).
            keyword.allSatisfy { $0.isASCII && !$0.isWhitespace && !"(){%*\"\\".contains($0) } ? keyword : nil
        }
    }

    static func incoming(
        _ message: IMAPClient.FetchedMessage, remoteId: String, blobId: String, mailboxRemoteIds: [String],
        preview: String = "", hasAttachment: Bool? = nil
    ) -> IncomingMessage? {
        let headerBytes = (message.headerData ?? message.raw ?? Data()) + Data("\r\n\r\n".utf8)
        let mime = MIMEPart.parse(headerBytes)
        func header(_ name: String) -> String? { mime.header(name) }

        var addresses: [IncomingMessage.Address] = []
        func add(_ role: AddressRole, _ name: String, groups groupRole: AddressRole? = nil) {
            for value in mime.headers(name) {
                let parsed = MailHeaders.addresses(value)
                for address in parsed.addresses {
                    addresses.append(.init(role: role, name: address.name, email: address.email))
                }
                if let groupRole {
                    for group in parsed.emptyGroups {
                        addresses.append(.init(role: groupRole, name: group, email: ""))
                    }
                }
            }
        }
        add(.from, "From")
        add(.sender, "Sender")
        add(.to, "To", groups: .toGroup)
        add(.cc, "Cc", groups: .ccGroup)
        add(.bcc, "Bcc")
        add(.replyTo, "Reply-To")

        let contentType = MailHeaders.value(of: header("Content-Type")) ?? ""
        let inferredAttachment = hasAttachment
            ?? (contentType == "multipart/mixed" || (!contentType.hasPrefix("text/") && !contentType.hasPrefix("multipart/") && !contentType.isEmpty))
        let dateHeader = header("Date")
        let sentAt = MailHeaders.date(dateHeader)
        let msgId = MailHeaders.messageIds(header("Message-ID")).first
        let inReplyTo = MailHeaders.messageIds(header("In-Reply-To")).first
        let refs = MailHeaders.messageIds(header("References"))
        let threadId = message.threadId ?? inReplyTo ?? refs.first ?? msgId ?? remoteId

        return IncomingMessage(
            remoteId: remoteId, threadId: threadId, blobId: blobId,
            mailboxRemoteIds: mailboxRemoteIds, keywords: keywords(from: message.flags),
            size: message.size ?? 0, receivedAt: message.internalDate ?? sentAt ?? Date(),
            sentAt: sentAt, messageIdHeader: msgId, inReplyTo: inReplyTo,
            subject: MailHeaders.decodeWords(header("Subject") ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            preview: preview, hasAttachment: inferredAttachment, addresses: addresses, references: refs,
            sentZone: sentAt == nil ? nil : JMAPAccountSync.zone(ofDateHeader: dateHeader) ?? 0)
    }

    static func sizeBatches<Item>(_ items: [Item], size: (Item) -> Int, maxCount: Int, maxBytes: Int) -> [[Item]] {
        var result: [[Item]] = []
        var current: [Item] = []
        var bytes = 0
        for item in items {
            let itemBytes = max(0, size(item))
            if !current.isEmpty && (current.count >= maxCount || bytes + itemBytes > maxBytes) {
                result.append(current)
                current = []
                bytes = 0
            }
            current.append(item)
            bytes += itemBytes
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}

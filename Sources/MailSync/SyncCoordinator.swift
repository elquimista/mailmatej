import Foundation
import GmailKit
import IMAPKit
import JMAPKit
import MailStore
import Network
import os

let syncLog = Logger(subsystem: "app.mailmatej", category: "sync")

public struct AccountSyncStatus: Sendable {
    public enum Phase: Sendable, Equatable {
        case idle
        case syncing
        /// A user-facing message (see `ErrorText.friendly`).
        case failed(String)
    }

    public var accountId: String
    public var phase: Phase
    public var lastSuccess: Date?
    /// The raw error behind `.failed`, for debug builds and logs.
    public var errorDetail: String?
    /// Full-download progress: messages stored locally / messages in the account.
    public var downloaded = 0
    public var total = 0
    public var isDownloading = false
    /// Local mailbox ids the download is working on right now.
    public var busyMailboxes: Set<Int64> = []
    /// Changes made while the server couldn't be reached, waiting to be made there.
    public var queuedChanges = 0
    /// A first (or repeated full) sync's progress: message headers downloaded, and in all.
    public var headersDownloaded = 0
    public var headersTotal = 0
    public var isDownloadingHeaders = false
    /// The first sync fetches whole messages (Gmail), not headers first: one phase, not two.
    public var headersAreWholeMessages = false
    /// Offline, as MailMate's Take Offline makes a source: not synced (its changes wait in the queue)
    /// until Take Online (see `SyncCoordinator.takeOnline`). Kept across launches.
    public var isOffline = false
    /// Offline because Google no longer takes this Gmail account's sign-in (MailMate takes such an
    /// account offline itself): Take Online signs in again first.
    public var needsSignIn = false
}

/// Runs sync for all accounts: a bounded number at a time, triggered by push, polling and the user.
/// Sync requests for an account that is already syncing are coalesced into one follow-up round.
public actor SyncCoordinator {
    public typealias CredentialsProvider = @Sendable (AccountRecord) throws -> Credentials
    /// A Gmail account's sign-in (its refresh token and the app's Google client).
    public typealias GoogleTokensProvider = @Sendable (AccountRecord) throws -> GoogleTokenSource
    /// A Yahoo or AOL Mail OAuth account's sign-in (its refresh token and the app's Yahoo client).
    public typealias YahooTokensProvider = @Sendable (AccountRecord) throws -> YahooTokenSource
    /// An Outlook / Microsoft 365 OAuth account's sign-in (its refresh token and the app's Microsoft client).
    public typealias OutlookTokensProvider = @Sendable (AccountRecord) throws -> OutlookTokenSource

    private let store: MailStore
    private let credentials: CredentialsProvider
    private let googleTokens: GoogleTokensProvider
    private let yahooTokens: YahooTokensProvider
    private let outlookTokens: OutlookTokensProvider
    /// New messages of an account, by remote id, after a sync (for rules).
    private let onArrived: @Sendable (String, [String]) -> Void
    private let onStatus: @Sendable (AccountSyncStatus) -> Void
    /// A queued change the server refused once it could be reached (its messages show the server's state).
    private let onQueuedChangeRefused: @Sendable (_ accountId: String, _ error: Error) -> Void
    private let limiter: AsyncLimiter
    private var pathMonitor: NWPathMonitor?
    private let urlSession: URLSession

    private var engines: [String: JMAPAccountSync] = [:]
    /// Gmail accounts: checked every `gmailPollInterval` (more often while the app is in use), and
    /// whenever their Inbox's IMAP IDLE announces something.
    private var gmailEngines: [String: GmailAccountSync] = [:]
    private var gmailPollTasks: [String: Task<Void, Never>] = [:]
    /// Each Gmail account's Inbox watched over IMAP IDLE (what Gmail announces there arrives at once).
    private var gmailWatchTasks: [String: Task<Void, Never>] = [:]
    /// IMAP + SMTP accounts (Yahoo Mail, AOL, iCloud, generic IMAP): Inbox watched over IMAP IDLE, plus periodic STATUS checks.
    private var imapEngines: [String: IMAPAccountSync] = [:]
    private var imapPollTasks: [String: Task<Void, Never>] = [:]
    private var imapWatchTasks: [String: Task<Void, Never>] = [:]
    private let imapPollInterval: CompatDuration = .seconds(60)
    private let imapActivePollInterval: CompatDuration = .seconds(20)
    private var lastIMAPCheck: [String: MonotonicClock.Instant] = [:]
    private let imapFullSyncLimiter = AsyncLimiter(limit: 2)
    /// Outlook / Microsoft 365 accounts synced via Microsoft Graph API delta queries.
    private var outlookEngines: [String: OutlookAccountSync] = [:]
    private var outlookPollTasks: [String: Task<Void, Never>] = [:]
    private let outlookPollInterval: CompatDuration = .seconds(60)
    private let outlookActivePollInterval: CompatDuration = .seconds(15)
    private var lastOutlookCheck: [String: MonotonicClock.Instant] = [:]
    private let outlookFullSyncLimiter = AsyncLimiter(limit: 2)
    private let gmailPollInterval: CompatDuration = .seconds(60)
    /// While the app is in use (and 2 minutes after), Gmail accounts are checked this often: Gmail's own
    /// IMAP announces changes made elsewhere late or not at all, while its history (2 quota units a
    /// look) has them at once.
    private let gmailActivePollInterval: CompatDuration = .seconds(10)
    private var inUse = false
    private var leftAt: MonotonicClock.Instant?
    private var lastGmailCheck: [String: MonotonicClock.Instant] = [:]
    /// JMAP accounts: when push last delivered anything (pings too), and when a sync last succeeded.
    private var lastPushSignal: [String: MonotonicClock.Instant] = [:]
    private var lastSynced: [String: MonotonicClock.Instant] = [:]
    /// JMAP accounts whose push works are still asked whether anything changed (see
    /// `JMAPAccountSync.serverChanged`), as push can stay quiet about some changes: this often while the
    /// app is in use (and 2 minutes after), else every `stateCheckInterval`. A sync counts as a look.
    private let stateCheckActiveInterval: CompatDuration = .seconds(30)
    private let stateCheckInterval: CompatDuration = .seconds(120)
    private var lastLooked: [String: MonotonicClock.Instant] = [:]
    private var stateCheckTask: Task<Void, Never>?
    private var statuses: [String: AccountSyncStatus] = [:]
    private var running: Set<String> = []
    private var pending: Set<String> = []
    private var pushTasks: [String: Task<Void, Never>] = [:]
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    private var fastPollTasks: [String: Task<Void, Never>] = [:]
    /// How often an account is checked for new mail while its push doesn't work.
    private let fastPollInterval: CompatDuration = .seconds(20)
    /// Full downloads run for at most this many accounts at a time, separately from syncing.
    private let downloadLimiter = AsyncLimiter(limit: 3)
    /// Gmail's quota is per account (and each paces itself), so more of them download at once.
    private let gmailDownloadLimiter = AsyncLimiter(limit: 10)
    /// Gmail full syncs (every message fetched whole: hours for an old account) take their rounds a few
    /// accounts at a time, apart from the slots other syncs use.
    private let gmailFullSyncLimiter = AsyncLimiter(limit: 3)
    /// JMAP initial/full syncs use their own lane so they never starve incremental syncs for other accounts.
    private let jmapFullSyncLimiter = AsyncLimiter(limit: 2)
    /// Bounds concurrent `serverChanged()` checks across many accounts.
    private let stateCheckLimiter = AsyncLimiter(limit: 4)
    /// Each account's changes go to its server one at a time, in the order they were made: two at once
    /// to the same message (read, then archived straight away) can be refused, or land the wrong way round.
    private var changeTurns: [String: AsyncLimiter] = [:]
    private var pollTask: Task<Void, Never>?

    public init(
        store: MailStore, maxConcurrentSyncs: Int = 6, credentials: @escaping CredentialsProvider,
        googleTokens: @escaping GoogleTokensProvider = { _ in throw GoogleOAuthError.signInExpired },
        yahooTokens: @escaping YahooTokensProvider = { _ in throw YahooOAuthError.signInExpired },
        outlookTokens: @escaping OutlookTokensProvider = { _ in throw OutlookOAuthError.signInExpired },
        onStatus: @escaping @Sendable (AccountSyncStatus) -> Void = { _ in },
        onArrived: @escaping @Sendable (_ accountId: String, _ remoteIds: [String]) -> Void = { _, _ in },
        onQueuedChangeRefused: @escaping @Sendable (_ accountId: String, _ error: Error) -> Void = { _, _ in }
    ) {
        self.store = store
        self.onQueuedChangeRefused = onQueuedChangeRefused
        self.credentials = credentials
        self.googleTokens = googleTokens
        self.yahooTokens = yahooTokens
        self.outlookTokens = outlookTokens
        self.onStatus = onStatus
        self.onArrived = onArrived
        self.limiter = AsyncLimiter(limit: maxConcurrentSyncs)
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        self.urlSession = URLSession(configuration: config)
    }

    /// Loads all enabled accounts, syncs them, and keeps them current with push plus a fallback poll.
    public func start(pollInterval: CompatDuration = .seconds(300), push: Bool = true) throws {
        try store.retryFailedDownloads()
        try loadAccounts(push: push)
        syncAll()
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.mmjSleep(for: pollInterval)
                await self?.checkAll()
            }
        }
        stateCheckTask?.cancel()
        stateCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.mmjSleep(for: .seconds(5))
                await self?.checkStatesIfDue()
            }
        }
        pathMonitor?.cancel()
        let monitor = NWPathMonitor()
        nonisolated(unsafe) var wasSatisfied = true
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            defer { wasSatisfied = satisfied }
            guard satisfied, !wasSatisfied else { return }
            Task { await self?.networkReturned() }
        }
        monitor.start(queue: DispatchQueue(label: "app.mailmatej.path"))
        pathMonitor = monitor
    }

    /// Creates engines for all enabled accounts without syncing them.
    public func loadAccounts(push: Bool) throws {
        for account in try store.accounts()
        where account.isEnabled && engines[account.id] == nil && gmailEngines[account.id] == nil
            && imapEngines[account.id] == nil && outlookEngines[account.id] == nil
        {
            register(account, push: push)
        }
    }

    public func stop() {
        pollTask?.cancel()
        stateCheckTask?.cancel()
        pathMonitor?.cancel()
        for task in downloadTasks.values { task.cancel() }
        downloadTasks.removeAll()
        for task in fastPollTasks.values { task.cancel() }
        for task in gmailPollTasks.values { task.cancel() }
        for task in gmailWatchTasks.values { task.cancel() }
        for task in imapPollTasks.values { task.cancel() }
        for task in imapWatchTasks.values { task.cancel() }
        for task in outlookPollTasks.values { task.cancel() }
        fastPollTasks.removeAll()
        for task in pushTasks.values { task.cancel() }
        pushTasks.removeAll()
        let toDisconnect = Array(imapEngines.values)
        Task { for engine in toDisconnect { await engine.disconnect() } }
    }

    public func addAccount(_ account: AccountRecord) {
        register(account, push: true)
        requestSync(account.id)
    }

    public func removeAccount(id: String) {
        pushTasks.removeValue(forKey: id)?.cancel()
        downloadTasks.removeValue(forKey: id)?.cancel()
        fastPollTasks.removeValue(forKey: id)?.cancel()
        engines.removeValue(forKey: id)
        gmailEngines.removeValue(forKey: id)
        gmailPollTasks.removeValue(forKey: id)?.cancel()
        gmailWatchTasks.removeValue(forKey: id)?.cancel()
        if let imap = imapEngines.removeValue(forKey: id) {
            Task { await imap.disconnect() }
        }
        imapPollTasks.removeValue(forKey: id)?.cancel()
        imapWatchTasks.removeValue(forKey: id)?.cancel()
        lastIMAPCheck.removeValue(forKey: id)
        outlookEngines.removeValue(forKey: id)
        outlookPollTasks.removeValue(forKey: id)?.cancel()
        lastOutlookCheck.removeValue(forKey: id)
        statuses.removeValue(forKey: id)
        lastLooked.removeValue(forKey: id)
        pending.remove(id)
    }

    public func syncAll() {
        for id in Array(engines.keys) + Array(gmailEngines.keys) + Array(imapEngines.keys) + Array(outlookEngines.keys) {
            requestSync(id)
        }
    }

    /// The timed check: an account whose push is delivering (a signal, even a ping, within the last
    /// `pushHealthy`) is left to it, but for a sync every `pushedCheckInterval` in case it missed
    /// something; Gmail accounts have checks of their own (`checkGmailIfDue`).
    private func checkAll() {
        let now = MonotonicClock.now
        for id in engines.keys where !Self.leftToPush(lastSignal: lastPushSignal[id], lastSynced: lastSynced[id], now: now) {
            requestSync(id)
        }
    }

    static func leftToPush(lastSignal: MonotonicClock.Instant?, lastSynced: MonotonicClock.Instant?, now: MonotonicClock.Instant) -> Bool {
        guard let lastSignal, let lastSynced else { return false }
        return now - lastSignal < pushHealthy && now - lastSynced < pushedCheckInterval
    }

    static let pushHealthy: CompatDuration = .seconds(90)  // push pings every 30 s
    static let pushedCheckInterval: CompatDuration = .seconds(1800)

    /// Accounts whose push works are asked whether anything changed that push didn't tell of (accounts
    /// whose push doesn't work are synced every `fastPollInterval` instead).
    private func checkStatesIfDue() {
        let now = MonotonicClock.now
        let interval = recentlyInUse ? stateCheckActiveInterval : stateCheckInterval
        for (id, engine) in engines
        where !running.contains(id) && statuses[id]?.isOffline != true
            && Self.stateCheckDue(lastSignal: lastPushSignal[id], lastLooked: lastLooked[id], now: now, interval: interval)
        {
            lastLooked[id] = now
            Task { await checkState(id, engine) }
        }
    }

    static func stateCheckDue(
        lastSignal: MonotonicClock.Instant?, lastLooked: MonotonicClock.Instant?, now: MonotonicClock.Instant, interval: CompatDuration
    ) -> Bool {
        guard let lastSignal, now - lastSignal < pushHealthy else { return false }
        return lastLooked.map { now - $0 >= interval } ?? true
    }

    private func checkState(_ accountId: String, _ engine: JMAPAccountSync) async {
        await stateCheckLimiter.acquire()
        defer { Task { await self.stateCheckLimiter.release() } }
        // A server that can't be reached is left to push and the timed check, which report it.
        guard (try? await engine.serverChanged()) == true, !running.contains(accountId) else { return }
        syncLog.notice("Push didn't tell of a change in \(engine.account.name, privacy: .public): syncing")
        requestSync(accountId)
    }

    /// Back online: everything syncs, which first makes the changes queued meanwhile, and push and
    /// Gmail's watches reconnect right away (including WebSockets that may be half-open after sleep).
    private func networkReturned() {
        for (id, engine) in engines where pushTasks[id] != nil { startPush(id, engine: engine) }
        for (id, engine) in gmailEngines where gmailWatchTasks[id] != nil { watchGmail(id, engine: engine) }
        for (id, engine) in imapEngines where imapWatchTasks[id] != nil { watchIMAP(id, engine: engine) }
        syncAll()
    }

    public func requestSync(_ accountId: String) {
        guard engines[accountId] != nil || gmailEngines[accountId] != nil
            || imapEngines[accountId] != nil || outlookEngines[accountId] != nil,
            statuses[accountId]?.isOffline != true
        else { return }
        if running.contains(accountId) {
            pending.insert(accountId)
            return
        }
        running.insert(accountId)
        Task { await runSync(accountId) }
    }

    // MARK: Offline

    /// Where an offline account is remembered (see `AccountSyncStatus.isOffline`): "user" when taken
    /// offline with Take Offline, else Google refused its sign-in.
    static let offlineState = "Offline"

    /// Take Offline: the account stops syncing (push, checks, downloads) until Take Online.
    public func takeOffline(_ accountId: String) {
        guard engines[accountId] != nil || gmailEngines[accountId] != nil
            || imapEngines[accountId] != nil || outlookEngines[accountId] != nil
        else { return }
        try? store.setSyncState("user", accountId: accountId, type: Self.offlineState)
        stopSyncing(accountId)
        update(accountId, .idle, offline: true, needsSignIn: false)
    }

    /// Takes a Gmail account offline when Google refuses its sign-in, as MailMate does: until Take
    /// Online signs in again.
    private func takeOffline(_ accountId: String, because error: Error) {
        try? store.setSyncState("signIn", accountId: accountId, type: Self.offlineState)
        stopSyncing(accountId)
        update(accountId, .failed(ErrorText.friendly(error)), detail: ErrorText.technical(error), offline: true, needsSignIn: true)
    }

    private func stopSyncing(_ accountId: String) {
        pushTasks.removeValue(forKey: accountId)?.cancel()
        fastPollTasks.removeValue(forKey: accountId)?.cancel()
        gmailWatchTasks.removeValue(forKey: accountId)?.cancel()
        gmailPollTasks.removeValue(forKey: accountId)?.cancel()
        imapWatchTasks.removeValue(forKey: accountId)?.cancel()
        imapPollTasks.removeValue(forKey: accountId)?.cancel()
        outlookPollTasks.removeValue(forKey: accountId)?.cancel()
        downloadTasks.removeValue(forKey: accountId)?.cancel()
        if let imap = imapEngines[accountId] {
            Task { await imap.disconnect() }
        }
    }

    /// What an offline account can't do: fetch what isn't downloaded yet (a message, an attachment).
    public struct AccountOffline: LocalizedError {
        public let accountName: String
        public var errorDescription: String? {
            "“\(accountName)” is offline, and this isn’t downloaded yet. Take it online to download it."
        }
    }

    /// Offline accounts don't reach their server, even for what's asked for there and then.
    private func refuseIfOffline(_ accountId: String) throws {
        guard statuses[accountId]?.isOffline == true else { return }
        throw AccountOffline(accountName: (try? store.account(id: accountId))?.name ?? accountId)
    }

    /// An account left offline stays so at launch (see `offlineState`); false when it's online.
    private func staysOffline(_ accountId: String) -> Bool {
        guard let state = try? store.syncState(accountId: accountId, type: Self.offlineState) else { return false }
        if state == "user" {
            update(accountId, .idle, offline: true, needsSignIn: false)
        } else {
            let account = try? store.account(id: accountId)
            let expired: Error
            if account?.usesOutlookOAuth == true {
                expired = OutlookOAuthError.signInExpired
            } else if account?.usesYahooOAuth == true {
                expired = YahooOAuthError.signInExpired
            } else {
                expired = GoogleOAuthError.signInExpired
            }
            takeOffline(accountId, because: expired)  // still: only signing in helps
        }
        reportQueue(accountId)  // the changes still waiting for it
        return true
    }

    /// Take Online: an offline account starts over, showing as syncing at once, and first makes the
    /// changes queued while it was offline. For a Gmail account Google refused the sign-in of, that's
    /// once it's signed in again (its new refresh token in the keychain).
    public func takeOnline(_ account: AccountRecord) {
        try? store.setSyncState(nil, accountId: account.id, type: Self.offlineState)
        downloadTasks.removeValue(forKey: account.id)?.cancel()  // started with the old sign-in
        register(account, push: true)
        update(account.id, .syncing, offline: false, needsSignIn: false)
        requestSync(account.id)
    }

    #if DEBUG
        public func debugGmailIMAPFlags(accountId: String, remoteId: String) async throws -> [Set<String>] {
            try await gmailEngines[accountId]?.debugIMAPFlags(remoteId: remoteId) ?? []
        }

        public func debugGmailFlags(accountId: String, fromScratch: Bool) async throws {
            try await gmailEngines[accountId]?.debugCheckFlags(fromScratch: fromScratch)
        }

        public func debugGmailStoreFlag(accountId: String, remoteId: String, flag: String, add: Bool) async throws {
            try await gmailEngines[accountId]?.debugStoreFlag(remoteId: remoteId, flag: flag, add: add)
        }

        public func debugGmailDrafts(accountId: String) async throws -> [String] {
            try await gmailEngines[accountId]?.debugDraftMessageIds() ?? []
        }

        /// See `JMAPAccountSync.debugExpireUploads`; then how many files the account has uploaded.
        public func debugExpireUploads(accountId: String, aged: Bool) async {
            await engines[accountId]?.debugExpireUploads(aged: aged)
        }

        public func debugUploadCount(accountId: String) async -> Int {
            await engines[accountId]?.debugUploadCount ?? 0
        }
    #endif

    /// Runs one sync round right now (bypassing coalescing). Used by the CLI.
    public func syncNow(_ accountId: String) async throws -> JMAPAccountSync.Result {
        guard let engine = engines[accountId] else { throw JMAPError.invalidResponse("unknown account") }
        return try await engine.sync()
    }

    public func downloadBlob(accountId: String, blobId: String, type: String, name: String) async throws -> Data {
        try refuseIfOffline(accountId)
        if let gmail = gmailEngines[accountId] { return try await gmail.downloadBlob(blobId: blobId, type: type, name: name) }
        if let imap = imapEngines[accountId] { return try await imap.downloadBlob(blobId: blobId, type: type, name: name) }
        if let outlook = outlookEngines[accountId] { return try await outlook.downloadBlob(blobId: blobId, type: type, name: name) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        return try await engine.downloadBlob(blobId: blobId, type: type, name: name)
    }

    public func fetchBody(messageId: Int64, accountId: String) async throws -> MessageBody {
        try refuseIfOffline(accountId)
        if let gmail = gmailEngines[accountId] { return try await gmail.fetchBody(messageId: messageId) }
        if let imap = imapEngines[accountId] { return try await imap.fetchBody(messageId: messageId) }
        if let outlook = outlookEngines[accountId] { return try await outlook.fetchBody(messageId: messageId) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        return try await engine.fetchBody(messageId: messageId)
    }

    /// Changes emails on the server (see `JMAPAccountSync.update`), then syncs so mailbox counts follow.
    /// Changes messages on the server (Email/set), or queues the change while it can't be reached.
    public func update(accountId: String, remoteIds: [String], patch: [String: JSONValue]) async throws {
        guard !remoteIds.isEmpty else { return }
        defer { requestSync(accountId) }
        try await makeOrQueue(.update(remoteIds: remoteIds, patch: patch), accountId: accountId)
    }

    /// See `JMAPAccountSync.ensureIdentities`.
    public func ensureIdentities(accountId: String, addresses: [String], name: String) async throws
        -> [(email: String, reason: String)]
    {
        if let gmail = gmailEngines[accountId] { return try await gmail.ensureIdentities(addresses, name: name) }
        if let imap = imapEngines[accountId] { return try await imap.ensureIdentities(addresses, name: name) }
        if let outlook = outlookEngines[accountId] { return try await outlook.ensureIdentities(addresses, name: name) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        return try await engine.ensureIdentities(addresses, name: name)
    }

    /// Makes a mailbox on the server; `pending`: the stand-in shown meanwhile (see `MailStore.addPendingMailbox`).
    public func createMailbox(
        accountId: String, name: String, role: String?, parentRemoteId: String? = nil, replacing pending: String? = nil
    ) async throws {
        if let gmail = gmailEngines[accountId] {
            return try await gmail.createMailbox(name: name, role: role, parentRemoteId: parentRemoteId, replacing: pending)
        }
        if let imap = imapEngines[accountId] {
            return try await imap.createMailbox(name: name, role: role, parentRemoteId: parentRemoteId, replacing: pending)
        }
        if let outlook = outlookEngines[accountId] {
            return try await outlook.createMailbox(name: name, role: role, parentRemoteId: parentRemoteId, replacing: pending)
        }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.createMailbox(name: name, role: role, parentRemoteId: parentRemoteId, replacing: pending)
    }

    /// Gives a mailbox a role on the server (JMAP) or locally (generic IMAP), or none.
    public func setMailboxRole(accountId: String, remoteId: String, role: String?) async throws {
        if gmailEngines[accountId] != nil {
            throw JMAPAccountSync.MailboxRefused(reason: "Gmail’s mailboxes can’t change their type.")
        }
        if outlookEngines[accountId] != nil {
            throw JMAPAccountSync.MailboxRefused(reason: "Outlook’s mailboxes keep the type their server gives them.")
        }
        if let imap = imapEngines[accountId] {
            return try await imap.setMailboxRole(remoteId: remoteId, role: role)
        }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.setMailboxRole(remoteId: remoteId, role: role)
    }

    /// Deletes mailboxes on the server, each after those inside it (`remoteIds` in that order).
    public func deleteMailboxes(accountId: String, remoteIds: [String]) async throws {
        if let gmail = gmailEngines[accountId] { return try await gmail.deleteMailboxes(remoteIds: remoteIds) }
        if let imap = imapEngines[accountId] { return try await imap.deleteMailboxes(remoteIds: remoteIds) }
        if let outlook = outlookEngines[accountId] { return try await outlook.deleteMailboxes(remoteIds: remoteIds) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.deleteMailboxes(remoteIds: remoteIds)
    }

    /// Copies a whole message into a mailbox of `accountId` (see `JMAPAccountSync.importMessage`).
    public func importMessage(
        accountId: String, _ raw: Data, mailboxRemoteId: String, keywords: [String], receivedAt: Date
    ) async throws {
        try await importInto(accountId, raw, mailboxRemoteId: mailboxRemoteId, keywords: keywords, receivedAt: receivedAt)
        requestSync(accountId)  // brings it in (one sync for many copied at once)
    }

    private func importInto(
        _ accountId: String, _ raw: Data, mailboxRemoteId: String, keywords: [String], receivedAt: Date
    ) async throws {
        if let gmail = gmailEngines[accountId] {
            return try await gmail.importMessage(raw, mailboxRemoteId: mailboxRemoteId, keywords: keywords, receivedAt: receivedAt)
        }
        if let imap = imapEngines[accountId] {
            return try await imap.importMessage(raw, mailboxRemoteId: mailboxRemoteId, keywords: keywords, receivedAt: receivedAt)
        }
        if let outlook = outlookEngines[accountId] {
            return try await outlook.importMessage(raw, mailboxRemoteId: mailboxRemoteId, keywords: keywords, receivedAt: receivedAt)
        }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.importMessage(raw, mailboxRemoteId: mailboxRemoteId, keywords: keywords, receivedAt: receivedAt)
    }

    public func restore(accountId: String, remoteIds: [String]) async throws {
        if let gmail = gmailEngines[accountId] { return try await gmail.restore(remoteIds: remoteIds) }
        if let imap = imapEngines[accountId] { return try await imap.restore(remoteIds: remoteIds) }
        if let outlook = outlookEngines[accountId] { return try await outlook.restore(remoteIds: remoteIds) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.restore(remoteIds: remoteIds)
    }

    /// Deletes messages for good, or queues that while the server can't be reached.
    public func destroy(accountId: String, remoteIds: [String]) async throws {
        guard !remoteIds.isEmpty else { return }
        defer { requestSync(accountId) }
        try await makeOrQueue(.destroy(remoteIds: remoteIds), accountId: accountId)
    }

    /// Moves a message to another account: imports its raw message (which must be stored locally, so
    /// the move can wait in the queue) into the target mailbox, then deletes the original. Queued while
    /// either server can't be reached.
    public func moveAcross(
        accountId: String, remoteId: String, blobId: String, toAccount targetAccountId: String, mailboxRemoteId: String,
        keywords: [String], receivedAt: Date
    ) async throws {
        defer { requestSync(accountId) }
        try await makeOrQueue(
            .moveAcross(
                remoteId: remoteId, blobId: blobId, targetAccountId: targetAccountId, mailboxRemoteId: mailboxRemoteId,
                keywords: keywords, receivedAt: receivedAt),
            accountId: accountId)
    }

    // MARK: Change queue

    /// Runs `work` once the account's changes before it are done (see `changeTurns`).
    private func inTurn<T>(_ accountId: String, _ work: () async throws -> T) async throws -> T {
        let turn = changeTurns[accountId] ?? AsyncLimiter(limit: 1)
        changeTurns[accountId] = turn
        await turn.acquire()
        do {
            let result = try await work()
            await turn.release()
            return result
        } catch {
            await turn.release()
            throw error
        }
    }

    /// Makes a change on the server once the account's earlier ones are done, unless older changes are
    /// still queued (it waits behind them, so changes reach the server in the order they were made) or
    /// the server can't be reached.
    private func makeOrQueue(_ change: QueuedChange, accountId: String) async throws {
        try await inTurn(accountId) { try await makeOrQueueInTurn(change, accountId: accountId) }
    }

    private func makeOrQueueInTurn(_ change: QueuedChange, accountId: String) async throws {
        if try statuses[accountId]?.isOffline == true || store.queuedChangeCount(accountId: accountId) > 0 {
            return try enqueue(change, accountId: accountId)
        }
        do {
            if let rest = try await make(change, accountId: accountId) { try enqueue(rest, accountId: accountId) }
        } catch where Self.canWait(error) {
            try enqueue(change, accountId: accountId)
        }
    }

    /// Whether a change that failed can wait in the queue: the server can't be reached, or Google wants
    /// the (Gmail) account signed in to again, after which it goes through.
    private static func canWait(_ error: Error) -> Bool {
        ErrorText.isUnreachable(error)
            || error as? GoogleOAuthError == .signInExpired
            || error as? YahooOAuthError == .signInExpired
            || error as? OutlookOAuthError == .signInExpired
    }

    private func enqueue(_ change: QueuedChange, accountId: String) throws {
        try store.enqueueChange(accountId: accountId, try JSONEncoder().encode(change))
        syncLog.notice("Queued a change for \(accountId, privacy: .public): it can't be made now")
        reportQueue(accountId)
    }

    /// Makes one change. Returns what's left of it when part went through and the rest couldn't (a move's
    /// delete after its copy was confirmed), so a retry doesn't copy the message twice.
    private func make(_ change: QueuedChange, accountId: String) async throws -> QueuedChange? {
        let gmail = gmailEngines[accountId]
        let imap = imapEngines[accountId]
        let outlook = outlookEngines[accountId]
        let engine = engines[accountId]
        guard gmail != nil || imap != nil || outlook != nil || engine != nil else { throw notLoaded(accountId) }
        func destroy(_ remoteIds: [String]) async throws {
            if let gmail {
                try await gmail.destroy(remoteIds: remoteIds)
            } else if let imap {
                try await imap.destroy(remoteIds: remoteIds)
            } else if let outlook {
                try await outlook.destroy(remoteIds: remoteIds)
            } else {
                try await engine!.destroy(remoteIds: remoteIds)
            }
        }
        switch change {
        case .update(let remoteIds, let patch):
            if let gmail {
                try await gmail.update(remoteIds: remoteIds, patch: patch)
            } else if let imap {
                try await imap.update(remoteIds: remoteIds, patch: patch)
            } else if let outlook {
                try await outlook.update(remoteIds: remoteIds, patch: patch)
            } else {
                try await engine!.update(remoteIds: remoteIds, patch: patch)
            }
        case .destroy(let remoteIds):
            try await destroy(remoteIds)
        case .moveAcross(let remoteId, let blobId, let targetAccountId, let mailboxRemoteId, let keywords, let receivedAt):
            guard let raw = store.blobs.read(accountId: accountId, blobId: blobId) else {
                throw JMAPError.invalidResponse("the message isn’t stored locally")
            }
            try await importInto(targetAccountId, raw, mailboxRemoteId: mailboxRemoteId, keywords: keywords, receivedAt: receivedAt)
            requestSync(targetAccountId)
            do {
                try await destroy([remoteId])
            } catch where Self.canWait(error) {
                return .destroy(remoteIds: [remoteId])
            }
        }
        return nil
    }

    /// Makes the account's queued changes, oldest first. Throws at the first one the server still can't
    /// be reached for (the sync waits too, so it can't bring back the server's older state over local
    /// changes). One the server refuses is dropped, its messages back to the server's state, and reported.
    private func flushQueue(_ accountId: String) async throws {
        try await inTurn(accountId) { try await flushQueueInTurn(accountId) }
    }

    private func flushQueueInTurn(_ accountId: String) async throws {
        let queued = try store.queuedChanges(accountId: accountId)
        guard !queued.isEmpty else { return }
        defer { reportQueue(accountId) }
        for item in queued {
            guard let change = try? JSONDecoder().decode(QueuedChange.self, from: item.change) else {
                try store.removeQueuedChange(id: item.id)
                continue
            }
            do {
                if let rest = try await make(change, accountId: accountId) {
                    try store.replaceQueuedChange(id: item.id, with: try JSONEncoder().encode(rest))
                    throw URLError(.networkConnectionLost)
                }
                try store.removeQueuedChange(id: item.id)
            } catch where Self.canWait(error) {
                throw error
            } catch {
                syncLog.error("A queued change was refused: \(ErrorText.technical(error), privacy: .public)")
                try store.removeQueuedChange(id: item.id)
                // Back to the server's state: refused updates are fetched again by the engine; messages
                // not deleted, or not moved, come back.
                switch change {
                case .update: break
                case .destroy(let remoteIds): try? await restore(accountId: accountId, remoteIds: remoteIds)
                case .moveAcross(let remoteId, _, _, _, _, _): try? await restore(accountId: accountId, remoteIds: [remoteId])
                }
                onQueuedChangeRefused(accountId, error)
            }
        }
    }

    private func reportQueue(_ accountId: String) {
        var status = statuses[accountId] ?? AccountSyncStatus(accountId: accountId, phase: .idle, lastSuccess: nil)
        status.queuedChanges = (try? store.queuedChangeCount(accountId: accountId)) ?? 0
        statuses[accountId] = status
        onStatus(status)
    }

    /// Sends a message from the account (see `JMAPAccountSync.send`), then syncs so it shows in Sent.
    public func send(accountId: String, _ message: OutgoingMessage, replacingDrafts: [String] = []) async throws {
        defer { requestSync(accountId) }
        if let gmail = gmailEngines[accountId] { return try await gmail.send(message, replacingDrafts: replacingDrafts) }
        if let imap = imapEngines[accountId] { return try await imap.send(message, replacingDrafts: replacingDrafts) }
        if let outlook = outlookEngines[accountId] { return try await outlook.send(message, replacingDrafts: replacingDrafts) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.send(message, replacingDrafts: replacingDrafts)
    }

    /// Saves a draft (see `JMAPAccountSync.saveDraft`), then syncs so it shows in Drafts.
    public func saveDraft(accountId: String, _ message: OutgoingMessage, replacing old: [String]) async throws -> String {
        defer { requestSync(accountId) }
        if let gmail = gmailEngines[accountId] { return try await gmail.saveDraft(message, replacing: old) }
        if let imap = imapEngines[accountId] { return try await imap.saveDraft(message, replacing: old) }
        if let outlook = outlookEngines[accountId] { return try await outlook.saveDraft(message, replacing: old) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        return try await engine.saveDraft(message, replacing: old)
    }

    public func destroyDrafts(accountId: String, _ remoteIds: [String]) async throws {
        if let gmail = gmailEngines[accountId] { return try await gmail.destroyDrafts(remoteIds) }
        if let imap = imapEngines[accountId] { return try await imap.destroyDrafts(remoteIds) }
        if let outlook = outlookEngines[accountId] { return try await outlook.destroyDrafts(remoteIds) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.destroyDrafts(remoteIds)
    }

    public func loadDraft(accountId: String, remoteId: String) async throws -> SavedDraft {
        if let gmail = gmailEngines[accountId] { return try await gmail.loadDraft(remoteId: remoteId) }
        if let imap = imapEngines[accountId] { return try await imap.loadDraft(remoteId: remoteId) }
        if let outlook = outlookEngines[accountId] { return try await outlook.loadDraft(remoteId: remoteId) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        return try await engine.loadDraft(remoteId: remoteId)
    }

    public func renameMailbox(accountId: String, remoteId: String, to name: String) async throws {
        if let gmail = gmailEngines[accountId] { return try await gmail.renameMailbox(remoteId: remoteId, to: name) }
        if let imap = imapEngines[accountId] { return try await imap.renameMailbox(remoteId: remoteId, to: name) }
        if let outlook = outlookEngines[accountId] { return try await outlook.renameMailbox(remoteId: remoteId, to: name) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.renameMailbox(remoteId: remoteId, to: name)
    }

    /// Changes a JMAP identity's signature on its server (Gmail's are changed in Gmail).
    public func setSignature(accountId: String, identityId: String, text: String, html: String) async throws {
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.setSignature(identityId: identityId, text: text, html: html)
    }

    public func redirect(accountId: String, remoteId: String, to recipients: [String], identityId: String, mailFrom: String) async throws {
        if let gmail = gmailEngines[accountId] { return try await gmail.redirect(remoteId: remoteId, to: recipients, mailFrom: mailFrom) }
        if let imap = imapEngines[accountId] { return try await imap.redirect(remoteId: remoteId, to: recipients, mailFrom: mailFrom) }
        if let outlook = outlookEngines[accountId] { return try await outlook.redirect(remoteId: remoteId, to: recipients, mailFrom: mailFrom) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        try await engine.redirect(remoteId: remoteId, to: recipients, identityId: identityId, mailFrom: mailFrom)
    }

    public func replyHeaders(accountId: String, remoteId: String) async throws -> (inReplyTo: [String], references: [String]) {
        if let gmail = gmailEngines[accountId] { return try await gmail.replyHeaders(remoteId: remoteId) }
        if let imap = imapEngines[accountId] { return try await imap.replyHeaders(remoteId: remoteId) }
        if let outlook = outlookEngines[accountId] { return try await outlook.replyHeaders(remoteId: remoteId) }
        guard let engine = engines[accountId] else { throw notLoaded(accountId) }
        return try await engine.replyHeaders(remoteId: remoteId)
    }

    // MARK: Private

    private func register(_ account: AccountRecord, push: Bool) {
        if account.isGmail { return registerGmail(account, poll: push) }
        if account.isOutlookGraph { return registerOutlook(account, poll: push) }
        if account.isIMAP { return registerIMAP(account, poll: push) }
        do {
            let engine = try JMAPAccountSync(
                account: account, credentials: try credentials(account), store: store, urlSession: urlSession)
            engines[account.id] = engine
            if !staysOffline(account.id), push { startPush(account.id, engine: engine) }
        } catch {
            update(account.id, failure: error)
        }
    }

    private func registerOutlook(_ account: AccountRecord, poll: Bool) {
        let engine: OutlookAccountSync
        do {
            engine = OutlookAccountSync(account: account, tokens: try outlookTokens(account), store: store, urlSession: urlSession)
            outlookEngines[account.id] = engine
        } catch {
            return update(account.id, failure: error)
        }
        guard !staysOffline(account.id), poll else { return }
        outlookPollTasks[account.id]?.cancel()
        outlookPollTasks[account.id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.mmjSleep(for: .seconds(5))
                await self?.checkOutlookIfDue(account.id)
            }
        }
    }

    private var outlookInterval: CompatDuration { recentlyInUse ? outlookActivePollInterval : outlookPollInterval }

    private func checkOutlookIfDue(_ accountId: String) {
        guard let last = lastOutlookCheck[accountId] else { return requestSync(accountId) }
        if MonotonicClock.now - last >= outlookInterval { requestSync(accountId) }
    }

    private func registerIMAP(_ account: AccountRecord, poll: Bool) {
        let engine: IMAPAccountSync
        do {
            if account.usesYahooOAuth {
                engine = try IMAPAccountSync(account: account, yahooTokens: try yahooTokens(account), store: store)
            } else if account.usesOutlookOAuth {
                engine = try IMAPAccountSync(account: account, outlookTokens: try outlookTokens(account), store: store)
            } else {
                engine = try IMAPAccountSync(account: account, credentials: try credentials(account), store: store)
            }
            imapEngines[account.id] = engine
        } catch {
            return update(account.id, failure: error)
        }
        guard !staysOffline(account.id), poll else { return }
        watchIMAP(account.id, engine: engine)
        imapPollTasks[account.id]?.cancel()
        imapPollTasks[account.id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.mmjSleep(for: .seconds(5))
                await self?.checkIMAPIfDue(account.id)
            }
        }
    }

    private func watchIMAP(_ accountId: String, engine: IMAPAccountSync) {
        imapWatchTasks[accountId]?.cancel()
        imapWatchTasks[accountId] = Task { [weak self] in
            await engine.watch { [weak self] in Task { [weak self] in await self?.requestSync(accountId) } }
        }
    }

    private var imapInterval: CompatDuration { recentlyInUse ? imapActivePollInterval : imapPollInterval }

    private func checkIMAPIfDue(_ accountId: String) {
        guard let last = lastIMAPCheck[accountId] else { return requestSync(accountId) }
        if MonotonicClock.now - last >= imapInterval { requestSync(accountId) }
    }

    /// A Gmail account: its Inbox watched over IMAP IDLE (changes made elsewhere arrive within
    /// seconds), and checked every `gmailPollInterval` in any case (a few short requests to Gmail's
    /// history), so a watch that stops working costs at most a minute's delay.
    private func registerGmail(_ account: AccountRecord, poll: Bool) {
        let engine: GmailAccountSync
        do {
            engine = GmailAccountSync(account: account, tokens: try googleTokens(account), store: store, urlSession: urlSession)
            gmailEngines[account.id] = engine
        } catch {
            return update(account.id, failure: error)
        }
        guard !staysOffline(account.id), poll else { return }
        watchGmail(account.id, engine: engine)
        gmailPollTasks[account.id]?.cancel()
        gmailPollTasks[account.id] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.mmjSleep(for: .seconds(5))
                await self?.checkGmailIfDue(account.id)
            }
        }
    }

    private func watchGmail(_ accountId: String, engine: GmailAccountSync) {
        gmailWatchTasks[accountId]?.cancel()
        gmailWatchTasks[accountId] = Task { [weak self] in
            await engine.watch { [weak self] in Task { [weak self] in await self?.requestSync(accountId) } }
        }
    }

    /// The app is in use (frontmost) or not: Gmail accounts are checked every 10 s while it is, and for
    /// 2 minutes after, else every minute; JMAP accounts are asked for changes push didn't tell of every
    /// 30 s, else every 2 minutes. Coming back checks them at once.
    public func setInUse(_ active: Bool) {
        if active {
            // Avoid firing a sync storm across all accounts on rapid ⌘Tab switches.
            let wasAway = leftAt.map { MonotonicClock.now - $0 >= .seconds(10) } ?? false
            if !inUse, wasAway {
                for id in gmailEngines.keys { requestSync(id) }
                for id in imapEngines.keys { requestSync(id) }
                for id in outlookEngines.keys { requestSync(id) }
                lastLooked.removeAll()
            }
            inUse = true
            leftAt = nil
        } else if inUse {
            inUse = false
            leftAt = .now
        }
    }

    private var recentlyInUse: Bool { inUse || leftAt.map { MonotonicClock.now - $0 < .seconds(120) } == true }

    private var gmailInterval: CompatDuration { recentlyInUse ? gmailActivePollInterval : gmailPollInterval }

    private func checkGmailIfDue(_ accountId: String) {
        guard let last = lastGmailCheck[accountId] else { return requestSync(accountId) }
        if MonotonicClock.now - last >= gmailInterval { requestSync(accountId) }
    }

    /// A Gmail check that's taking a while shows as syncing (a quick one, every 10 s, doesn't flicker).
    private func showSyncing(_ accountId: String) {
        guard running.contains(accountId), statuses[accountId]?.phase != .syncing, statuses[accountId]?.isOffline != true else { return }
        update(accountId, .syncing)
    }

    private func runSync(_ accountId: String) async {
        repeat {
            pending.remove(accountId)
            if statuses[accountId]?.isOffline == true { break }
            if let gmail = gmailEngines[accountId] {
                // A full sync goes in rounds (see `GmailAccountSync.fullSync`), taking turns with other
                // accounts' full syncs, never holding a slot that checks for new mail and sending changes
                // wait for.
                let slots = (try? await gmail.listsEverything()) == true ? gmailFullSyncLimiter : limiter
                await slots.acquire()
                lastGmailCheck[accountId] = .now
                let spinner = Task { [weak self] in
                    try? await Task.mmjSleep(for: .seconds(1.5))
                    if !Task.isCancelled { await self?.showSyncing(accountId) }
                }
                defer { spinner.cancel() }
                do {
                    try await flushQueue(accountId)
                    // Rules run on new mail as each message is stored (it can take a while for many).
                    let result = try await gmail.sync(
                        progress: { [weak self] downloaded, total in
                            await self?.reportHeaders(accountId, downloaded: downloaded, total: total, whole: true)
                        },
                        arrived: { [onArrived] remoteIds in onArrived(accountId, remoteIds) })
                    if result.unfinished {
                        pending.insert(accountId)  // the next round, after those waiting for theirs
                    } else {
                        endHeaders(accountId)
                        update(accountId, .idle, success: true)
                        startDownloads(accountId)
                    }
                } catch {
                    endHeaders(accountId)
                    update(accountId, failure: error)
                }
                await slots.release()
                continue
            }
            if let imap = imapEngines[accountId] {
                let isInitial = (try? await imap.isInitialSync()) == true
                let slots = isInitial ? imapFullSyncLimiter : limiter
                await slots.acquire()
                lastIMAPCheck[accountId] = .now
                let spinner = Task { [weak self] in
                    try? await Task.mmjSleep(for: .seconds(1.5))
                    if !Task.isCancelled { await self?.showSyncing(accountId) }
                }
                defer { spinner.cancel() }
                var arrived: [String] = []
                var succeeded = false
                do {
                    try await flushQueue(accountId)
                    let result = try await imap.sync { [weak self] downloaded, total in
                        await self?.reportHeaders(accountId, downloaded: downloaded, total: total)
                    }
                    endHeaders(accountId)
                    update(accountId, .idle, success: true)
                    arrived = result.arrived
                    succeeded = true
                } catch {
                    endHeaders(accountId)
                    update(accountId, failure: error)
                }
                await slots.release()
                if succeeded {
                    for batch in arrived.chunked(25).map(Array.init) {
                        try? await imap.fetchBodies(remoteIds: batch)
                        onArrived(accountId, batch)
                    }
                    startDownloads(accountId)
                }
                continue
            }
            if let outlook = outlookEngines[accountId] {
                let isInitial = (try? await outlook.isInitialSync()) == true
                let slots = isInitial ? outlookFullSyncLimiter : limiter
                await slots.acquire()
                lastOutlookCheck[accountId] = .now
                let spinner = Task { [weak self] in
                    try? await Task.mmjSleep(for: .seconds(1.5))
                    if !Task.isCancelled { await self?.showSyncing(accountId) }
                }
                defer { spinner.cancel() }
                var arrived: [String] = []
                var succeeded = false
                do {
                    try await flushQueue(accountId)
                    let result = try await outlook.sync { [weak self] downloaded, total in
                        await self?.reportHeaders(accountId, downloaded: downloaded, total: total)
                    }
                    endHeaders(accountId)
                    update(accountId, .idle, success: true)
                    arrived = result.arrived
                    succeeded = true
                } catch {
                    endHeaders(accountId)
                    update(accountId, failure: error)
                }
                await slots.release()
                if succeeded {
                    for batch in arrived.chunked(25).map(Array.init) {
                        try? await outlook.fetchBodies(remoteIds: batch)
                        onArrived(accountId, batch)
                    }
                    startDownloads(accountId)
                }
                continue
            }
            guard let engine = engines[accountId] else { break }
            let isInitial = (try? store.syncState(accountId: accountId, type: "Email")) == nil
            let jmapSlots = isInitial ? jmapFullSyncLimiter : limiter
            await jmapSlots.acquire()
            update(accountId, .syncing)
            var arrived: [String] = []
            var succeeded = false
            do {
                try await flushQueue(accountId)
                let result = try await engine.sync { [weak self] downloaded, total in
                    await self?.reportHeaders(accountId, downloaded: downloaded, total: total)
                }
                endHeaders(accountId)
                lastSynced[accountId] = .now
                lastLooked[accountId] = .now
                update(accountId, .idle, success: true)
                arrived = result.arrived
                succeeded = true
            } catch {
                endHeaders(accountId)
                update(accountId, failure: error)
            }
            // Release the shared sync slot BEFORE fetching arrived bodies so large arrivals never
            // head-of-line block other accounts' incremental syncs.
            await jmapSlots.release()
            if succeeded {
                // Rules see new mail whole, as MailMate's run once a message is downloaded: its text and
                // parts (a calendar invite's) are fetched first, 25 at a time, each batch's rules run as
                // it's stored. One that can't be fetched still gets its rules, on what's known of it.
                for batch in arrived.chunked(25).map(Array.init) {
                    try? await engine.fetchBodies(remoteIds: batch)
                    onArrived(accountId, batch)
                }
                startDownloads(accountId)
            }
        } while pending.contains(accountId)
        running.remove(accountId)
    }

    /// A full sync's progress, as the engine downloads message headers (called in order, from within
    /// its sync, so it never comes after `endHeaders`).
    private func reportHeaders(_ accountId: String, downloaded: Int, total: Int, whole: Bool = false) {
        #if DEBUG
            if ProcessInfo.processInfo.environment["MMJ_DEBUG_GMAIL"] != nil { NSLog("MMJ header progress \(accountId): \(downloaded) of \(total)") }
        #endif
        var status = statuses[accountId] ?? AccountSyncStatus(accountId: accountId, phase: .syncing, lastSuccess: nil)
        status.isDownloadingHeaders = true
        status.headersAreWholeMessages = whole
        status.headersDownloaded = downloaded
        status.headersTotal = max(total, downloaded)
        statuses[accountId] = status
        onStatus(status)
    }

    private func endHeaders(_ accountId: String) {
        guard var status = statuses[accountId], status.isDownloadingHeaders else { return }
        status.isDownloadingHeaders = false
        statuses[accountId] = status
        onStatus(status)
    }

    // MARK: Full download

    /// Starts downloading the account's messages that aren't stored locally yet (no-op if running).
    public func startDownloads(_ accountId: String) {
        guard downloadTasks[accountId] == nil, statuses[accountId]?.isOffline != true else { return }
        if (try? store.hasPendingDownloads(accountId: accountId)) != true {
            // Nothing waiting to download: skip spawning a loop, scanning the whole account, and waking the UI.
            if let current = statuses[accountId], current.isDownloading || current.downloaded < current.total {
                reportDownloadProgress(accountId, active: false)
            }
            return
        }
        if let gmail = gmailEngines[accountId] {
            downloadTasks[accountId] = Task {
                // No pause between batches: Gmail's limit is per request, and the requests pace themselves.
                await downloadLoop(accountId, name: gmail.account.name, gmail: true) {
                    try await gmail.downloadNextBatch { [weak self] in
                        await self?.reportDownloadProgress(accountId, active: true)
                    }
                }
            }
        } else if let imap = imapEngines[accountId] {
            downloadTasks[accountId] = Task {
                await downloadLoop(accountId, name: imap.account.name) {
                    try await imap.downloadNextBatch { [weak self] in
                        await self?.reportDownloadProgress(accountId, active: true)
                    }
                }
            }
        } else if let outlook = outlookEngines[accountId] {
            downloadTasks[accountId] = Task {
                await downloadLoop(accountId, name: outlook.account.name) {
                    try await outlook.downloadNextBatch { [weak self] in
                        await self?.reportDownloadProgress(accountId, active: true)
                    }
                }
            }
        } else if let engine = engines[accountId] {
            downloadTasks[accountId] = Task {
                await downloadLoop(accountId, name: engine.account.name) { try await engine.downloadNextBatch() }
            }
        }
    }

    private func downloadLoop(
        _ accountId: String, name: String, gmail: Bool = false, next: @escaping () async throws -> JMAPAccountSync.DownloadBatchResult
    ) async {
        let limiter = gmail ? gmailDownloadLimiter : downloadLimiter
        reportDownloadProgress(accountId, active: true)
        var backoff = 5.0
        downloading: while !Task.isCancelled {
            // A slot per batch, not per download: accounts take turns, so one account's first download
            // never holds back another's new mail (which shows only once it's downloaded).
            await limiter.acquire()
            #if DEBUG
                // A slow server's downloads, to see new mail show up only once it's downloaded.
                if let seconds = Double(ProcessInfo.processInfo.environment["MMJ_DEBUG_SLOW_DOWNLOAD"] ?? "") {
                    try? await Task.mmjSleep(for: .seconds(seconds))
                }
            #endif
            let outcome: Swift.Result<JMAPAccountSync.DownloadBatchResult, Error>
            do {
                reportBusyMailboxes(accountId, (try? store.mailboxIdsOfPendingDownloads(accountId: accountId, limit: 25)) ?? [])
                outcome = .success(try await next())
            } catch {
                outcome = .failure(error)
            }
            await limiter.release()
            switch outcome {
            case .success(let result):
                reportDownloadProgress(accountId, active: true)
                if result.processed == 0 { break downloading }
                // On at once: accounts take turns by the slot, and a server that pushes back (rate limits)
                // fails a batch, which waits below.
                backoff = 5
            case .failure(let error):
                syncLog.error("Download failed for \(name, privacy: .public): \(ErrorText.technical(error), privacy: .public)")
                if backoff > 600 { break downloading }  // Give up until the next sync restarts it.
                try? await Task.mmjSleep(for: .seconds(backoff))
                backoff *= 2
            }
        }
        // A cancelled one was taken off by whoever cancelled it, who may have started another since.
        guard !Task.isCancelled else { return }
        downloadTasks[accountId] = nil
        reportBusyMailboxes(accountId, [])
        reportDownloadProgress(accountId, active: false)
    }

    private func reportBusyMailboxes(_ accountId: String, _ ids: Set<Int64>) {
        var status = statuses[accountId] ?? AccountSyncStatus(accountId: accountId, phase: .idle, lastSuccess: nil)
        guard status.busyMailboxes != ids else { return }
        status.busyMailboxes = ids
        statuses[accountId] = status
        onStatus(status)
    }

    private func reportDownloadProgress(_ accountId: String, active: Bool) {
        guard let progress = try? store.downloadProgress(accountId: accountId) else { return }
        let downloading = active && progress.downloaded < progress.total
        var status = statuses[accountId] ?? AccountSyncStatus(accountId: accountId, phase: .idle, lastSuccess: nil)
        guard status.downloaded != progress.downloaded || status.total != progress.total || status.isDownloading != downloading else {
            return
        }
        status.downloaded = progress.downloaded
        status.total = progress.total
        status.isDownloading = downloading
        statuses[accountId] = status
        onStatus(status)
    }

    /// Keeps a push connection open: WebSocket first (proxies don't buffer it), EventSource as the
    /// fallback. A connection that delivers nothing at all — not even the server's pings — counts as
    /// broken; while push is broken the account is checked for new mail every 20 s instead. Once push
    /// connects again after a drop, the account syncs at once.
    private func startPush(_ accountId: String, engine: JMAPAccountSync) {
        pushTasks[accountId]?.cancel()
        pushTasks[accountId] = Task { [weak self] in
            let name = engine.account.name
            var transport: JMAPAccountSync.PushTransport = await engine.supportsWebSocketPush() ? .webSocket : .eventSource
            var backoff: Double = 5
            var reconnecting = false
            while !Task.isCancelled {
                let started = MonotonicClock.now
                var signals = 0
                var failure: String?
                do {
                    let stream = try await engine.pushSignals(transport)
                    syncLog.notice("Push connecting over \(transport.rawValue, privacy: .public) for \(name, privacy: .public)")
                    // Connected again after a drop, so the server is back (restarted, say): the sync that
                    // failed while it was away runs again now, clearing its warning and catching up on what
                    // changed, rather than waiting for new mail or the next check (the first ping is 30 s off).
                    if reconnecting { await self?.requestSync(accountId) }
                    for try await signal in stream {
                        signals += 1
                        await self?.pushSignalled(accountId)
                        if signals == 1 {
                            syncLog.notice("Push working over \(transport.rawValue, privacy: .public) for \(name, privacy: .public)")
                            await self?.setPushWorking(accountId, true, name: name)
                        }
                        if case .changed = signal, !Self.quietPush { await self?.requestSync(accountId) }
                    }
                } catch {
                    failure = ErrorText.technical(error)
                }
                guard !Task.isCancelled else { return }
                reconnecting = true
                let seconds = (MonotonicClock.now - started).components.seconds
                syncLog.notice("Push over \(transport.rawValue, privacy: .public) ended for \(name, privacy: .public) after \(seconds)s with \(signals) signals\(failure.map { ": " + $0 } ?? "", privacy: .public)")
                if signals == 0 {
                    await self?.setPushWorking(accountId, false, name: name)
                    // Try the other transport next.
                    if transport == .webSocket {
                        transport = .eventSource
                    } else if await engine.supportsWebSocketPush() {
                        transport = .webSocket
                    }
                } else {
                    backoff = 5
                }
                await self?.requestSync(accountId)  // Catch up on anything missed while disconnected.
                try? await Task.mmjSleep(for: .seconds(backoff))
                if signals == 0 { backoff = min(backoff * 2, 300) }
            }
        }
    }

    private func pushSignalled(_ accountId: String) { lastPushSignal[accountId] = .now }

    /// MMJ_DEBUG_QUIET_PUSH in a debug build: push tells of no changes, only that it works (as Fastmail's
    /// does of mail filed in Junk).
    static var quietPush: Bool {
        #if DEBUG
            ProcessInfo.processInfo.environment["MMJ_DEBUG_QUIET_PUSH"] != nil
        #else
            false
        #endif
    }

    /// Fast polling covers an account while its push doesn't work.
    private func setPushWorking(_ accountId: String, _ working: Bool, name: String) {
        if working {
            fastPollTasks.removeValue(forKey: accountId)?.cancel()
        } else if fastPollTasks[accountId] == nil {
            syncLog.notice("Push not working for \(name, privacy: .public); checking for new mail every \(Int(self.fastPollInterval.components.seconds))s")
            fastPollTasks[accountId] = Task { [weak self, fastPollInterval] in
                while !Task.isCancelled {
                    try? await Task.mmjSleep(for: fastPollInterval)
                    await self?.requestSync(accountId)
                }
            }
        }
    }

    private func notLoaded(_ accountId: String) -> Error {
        JMAPError.invalidResponse("account not loaded")
    }

    private func update(_ accountId: String, failure error: Error) {
        let name = engines[accountId]?.account.name ?? gmailEngines[accountId]?.account.name
            ?? imapEngines[accountId]?.account.name ?? outlookEngines[accountId]?.account.name ?? accountId
        syncLog.error("Sync failed for \(name, privacy: .public): \(ErrorText.technical(error), privacy: .public)")
        if error as? GoogleOAuthError == .signInExpired
            || error as? YahooOAuthError == .signInExpired
            || error as? OutlookOAuthError == .signInExpired
        {
            return takeOffline(accountId, because: error)
        }
        update(accountId, .failed(ErrorText.friendly(error)), detail: ErrorText.technical(error))
    }

    /// `offline` and `needsSignIn` change those (nil keeps them: a sync that ends after Take Offline
    /// leaves the account offline).
    private func update(
        _ accountId: String, _ phase: AccountSyncStatus.Phase, success: Bool = false, detail: String? = nil,
        offline: Bool? = nil, needsSignIn: Bool? = nil
    ) {
        var status = statuses[accountId] ?? AccountSyncStatus(accountId: accountId, phase: .idle, lastSuccess: nil)
        let offline = offline ?? status.isOffline, needsSignIn = needsSignIn ?? status.needsSignIn
        // Nothing to tell when nothing shown changes (a quiet Gmail check, every 10 s while in use).
        let changed = status.phase != phase || status.errorDetail != detail || status.isOffline != offline
            || status.needsSignIn != needsSignIn
        status.phase = phase
        status.errorDetail = detail
        status.isOffline = offline
        status.needsSignIn = needsSignIn
        if success { status.lastSuccess = Date() }
        statuses[accountId] = status
        if changed { onStatus(status) }
    }
}

/// A counting semaphore for async code.
actor AsyncLimiter {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = max(1, limit) }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            active -= 1
        } else {
            waiters.removeFirst().resume()
        }
    }
}

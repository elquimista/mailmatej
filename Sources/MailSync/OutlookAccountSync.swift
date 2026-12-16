import Foundation
import IMAPKit
import JMAPKit
import MailStore

/// Keeps one Outlook / Microsoft 365 account in sync with `MailStore` via Microsoft Graph API
/// (`/me/mailFolders`, per-folder `/messages/delta`, `/$value` raw RFC 5322 downloads, `/sendMail`).
public actor OutlookAccountSync {
    public let account: AccountRecord
    private let client: any OutlookGraphAPI
    private let store: MailStore

    private var knownFolders: [OutlookGraphClient.MailFolder] = []
    private var lastFolderSync: Date?
    private var storedFolderSignature: [String]?
    private var lastIdentitySync: Date?

    static let initialDoneState = "OutlookInitialDone"
    static let deltaStatePrefix = "OutlookDelta:"
    static let folderSyncInterval: TimeInterval = 300
    /// Microsoft Graph allows 4 concurrent requests per mailbox.
    static let downloadConcurrency = 4

    public init(
        account: AccountRecord, tokens: OutlookTokenSource, store: MailStore, urlSession: URLSession = .shared
    ) {
        self.init(account: account, client: OutlookGraphClient(tokens: tokens, session: urlSession), store: store)
    }

    public init(account: AccountRecord, client: any OutlookGraphAPI, store: MailStore) {
        self.account = account
        self.client = client
        self.store = store
    }

    public func isInitialSync() throws -> Bool {
        try store.syncState(accountId: account.id, type: Self.initialDoneState) == nil
    }

    // MARK: Sync

    /// One sync round: identities, folders, then delta sync for every folder.
    @discardableResult
    public func sync(
        progress: @escaping @Sendable (_ downloaded: Int, _ total: Int) async -> Void = { _, _ in }
    ) async throws -> JMAPAccountSync.Result {
        var result = JMAPAccountSync.Result()
        let initial = try isInitialSync()

        if lastIdentitySync.map({ Date().timeIntervalSince($0) > JMAPAccountSync.identityInterval }) ?? true {
            try syncIdentities()
        }

        if initial || knownFolders.isEmpty
            || lastFolderSync.map({ Date().timeIntervalSince($0) > Self.folderSyncInterval }) ?? true
        {
            result.mailboxes = try await syncFolders()
        }

        let ordered = Self.orderedForSync(knownFolders)
        let totalEstimated = initial ? ordered.reduce(0) { $0 + max(0, $1.totalItemCount) } : 0
        let fetchedCounter = ProgressCounter()
        if initial { await progress(0, totalEstimated) }

        // Track additions/moves vs removals across ALL folders before deleting so a move
        // (Inbox -> Archive) updates message_mailbox without deleting the message or its blob.
        var seenInFolder: [String: String] = [:]
        var removedFromFolders: [String: Set<String>] = [:]

        // Sync up to 4 folders concurrently (Graph's per-mailbox concurrency limit) while keeping Inbox first.
        try await withThrowingTaskGroup(of: (folderId: String, outcome: FolderDeltaOutcome).self) { group in
            var nextIndex = 0
            func launchNext() {
                guard nextIndex < ordered.count else { return }
                let folder = ordered[nextIndex]
                nextIndex += 1
                group.addTask {
                    let outcome = try await self.syncFolder(
                        folder, isInitial: initial,
                        onPage: { count in
                            let soFar = await fetchedCounter.add(count)
                            if initial { await progress(soFar, max(totalEstimated, soFar)) }
                        })
                    return (folder.id, outcome)
                }
            }
            for _ in 0..<min(Self.downloadConcurrency, ordered.count) { launchNext() }
            while let (folderId, folderOutcome) = try await group.next() {
                result.created += folderOutcome.created
                result.updated += folderOutcome.updated
                result.arrived += folderOutcome.arrived
                for id in folderOutcome.seenIds { seenInFolder[id] = folderId }
                for id in folderOutcome.removedIds { removedFromFolders[id, default: []].insert(folderId) }
                launchNext()
            }
        }

        // Reconcile removed IDs that were NOT re-seen in another folder during this round.
        let candidates = removedFromFolders.keys.filter { seenInFolder[$0] == nil }
        if !candidates.isEmpty {
            let existing = try store.keywordsAndMailboxes(accountId: account.id, remoteIds: Array(candidates))
            var toDelete: [String] = []
            var toUpdate: [String: (keywords: Set<String>, mailboxes: Set<String>)] = [:]
            for id in candidates {
                guard let current = existing[id] else { continue }
                let gone = removedFromFolders[id] ?? []
                let remaining = current.mailboxes.subtracting(gone)
                if remaining.isEmpty {
                    toDelete.append(id)
                } else if remaining != current.mailboxes {
                    toUpdate[id] = (current.keywords, remaining)
                }
            }
            if !toUpdate.isEmpty {
                try store.setKeywordsAndMailboxes(accountId: account.id, toUpdate)
                result.updated += toUpdate.count
            }
            if !toDelete.isEmpty {
                try store.deleteMessages(accountId: account.id, remoteIds: toDelete)
                result.destroyed += toDelete.count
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

    private struct FolderDeltaOutcome: Sendable {
        var created = 0
        var updated = 0
        var arrived: [String] = []
        var seenIds: Set<String> = []
        var removedIds: Set<String> = []
    }

    private func deltaKey(_ folderId: String) -> String { Self.deltaStatePrefix + folderId }

    private func syncFolder(
        _ folder: OutlookGraphClient.MailFolder, isInitial: Bool,
        onPage: @escaping @Sendable (Int) async -> Void
    ) async throws -> FolderDeltaOutcome {
        let savedDelta = try store.syncState(accountId: account.id, type: deltaKey(folder.id))
        do {
            return try await runFolderDelta(folder, deltaLink: savedDelta, isInitial: isInitial, onPage: onPage)
        } catch OutlookGraphError.deltaExpired {
            try store.setSyncState(nil, accountId: account.id, type: deltaKey(folder.id))
            return try await runFolderDelta(folder, deltaLink: nil, isInitial: true, onPage: onPage)
        }
    }

    private func runFolderDelta(
        _ folder: OutlookGraphClient.MailFolder, deltaLink: String?, isInitial: Bool,
        onPage: @escaping @Sendable (Int) async -> Void
    ) async throws -> FolderDeltaOutcome {
        var out = FolderDeltaOutcome()
        let hadDelta = deltaLink != nil
        var cursor = deltaLink

        while true {
            try Task.checkCancellation()
            let page = try await client.deltaMessages(folderId: folder.id, deltaLink: cursor)
            out.removedIds.formUnion(page.removedIds)

            if !page.messages.isEmpty {
                let ids = page.messages.map(\.id)
                let existing = try store.keywordsAndMailboxes(accountId: account.id, remoteIds: ids)
                var incoming: [IncomingMessage] = []
                var stateUpdates: [String: (keywords: Set<String>, mailboxes: Set<String>)] = [:]

                for msg in page.messages {
                    out.seenIds.insert(msg.id)
                    let targetFolder = msg.parentFolderId ?? folder.id
                    if let have = existing[msg.id] {
                        // Existing message: merge sparse delta fields without clobbering headers/body/downloadState.
                        var keywords = have.keywords
                        if let isRead = msg.isRead {
                            if isRead { keywords.insert("$seen") } else { keywords.remove("$seen") }
                        }
                        if let isFlagged = msg.isFlagged {
                            if isFlagged { keywords.insert("$flagged") } else { keywords.remove("$flagged") }
                        }
                        if let isDraft = msg.isDraft {
                            if isDraft { keywords.insert("$draft") } else { keywords.remove("$draft") }
                        }
                        let mailboxes: Set<String> = [targetFolder]
                        if keywords != have.keywords || mailboxes != have.mailboxes {
                            stateUpdates[msg.id] = (keywords, mailboxes)
                        }
                    } else {
                        incoming.append(Self.incoming(msg, folderId: targetFolder))
                        if !isInitial && hadDelta {
                            out.arrived.append(msg.id)
                        }
                    }
                }

                if !incoming.isEmpty {
                    try store.upsertMessages(accountId: account.id, incoming)
                    out.created += incoming.count
                }
                if !stateUpdates.isEmpty {
                    try store.setKeywordsAndMailboxes(accountId: account.id, stateUpdates)
                    out.updated += stateUpdates.count
                }
                await onPage(page.messages.count)
            }

            if let next = page.nextLink, !next.isEmpty {
                cursor = next
            } else {
                if let finalDelta = page.deltaLink, !finalDelta.isEmpty {
                    try store.setSyncState(finalDelta, accountId: account.id, type: deltaKey(folder.id))
                }
                break
            }
        }
        return out
    }

    // MARK: Folders & Identities

    private func syncFolders() async throws -> Int {
        let rawFolders = try await client.listFolders()
        var excludedIds = Set(
            rawFolders.filter {
                $0.parentFolderId == nil && $0.role == nil && OutlookGraphClient.isHiddenTopLevelFolder($0)
            }.map(\.id))
        var grew = !excludedIds.isEmpty
        while grew {
            grew = false
            for folder in rawFolders where !excludedIds.contains(folder.id) {
                if let parent = folder.parentFolderId, excludedIds.contains(parent) {
                    excludedIds.insert(folder.id)
                    grew = true
                }
            }
        }
        let folders = rawFolders.filter { !excludedIds.contains($0.id) }
        knownFolders = folders
        lastFolderSync = Date()

        let counts = try store.mailboxCounts(accountId: account.id)
        let incoming = folders.map { folder -> IncomingMailbox in
            let count = counts[folder.id]
            return IncomingMailbox(
                remoteId: folder.id,
                parentRemoteId: folder.parentFolderId,
                name: folder.role == "inbox" ? "Inbox" : folder.displayName,
                role: folder.role,
                sortOrder: IMAPAccountSync.sortOrder(for: folder.role),
                totalEmails: count?.total ?? folder.totalItemCount,
                unreadEmails: count?.unread ?? folder.unreadItemCount)
        }
        let signature = incoming.map { "\($0.remoteId)|\($0.parentRemoteId ?? "")|\($0.name)|\($0.role ?? "")" }.sorted()
        guard signature != storedFolderSignature else { return 0 }
        try store.applyMailboxes(accountId: account.id, upserts: incoming, destroyed: [], replaceAll: true)
        storedFolderSignature = signature
        return incoming.count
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

    // MARK: Bodies & Full Download

    public func fetchBody(messageId: Int64) async throws -> MessageBody {
        guard let detail = try store.detail(id: messageId) else {
            throw OutlookGraphError.notFound
        }
        let raw = try await rawMessage(detail.remoteId, blobId: detail.blobId)
        let (body, parts) = BodyStructure.render(raw: raw, blobId: detail.blobId)
        try store.saveBody(messageId: messageId, body, parts: parts)
        try store.setDownloadState(1, messageIds: [messageId])
        return body
    }

    public func fetchBodies(remoteIds: [String]) async throws {
        guard !remoteIds.isEmpty else { return }
        let idsByRemote = try store.messageIDsByRemoteID(accountId: account.id, remoteIds: remoteIds)
        let blobsByRemote = try store.blobIDsByRemoteID(accountId: account.id, remoteIds: remoteIds)
        let client = self.client
        let store = self.store
        let accountId = self.account.id
        let chunks = stride(from: 0, to: remoteIds.count, by: OutlookGraphClient.rawBatchSize).map {
            Array(remoteIds[$0..<min($0 + OutlookGraphClient.rawBatchSize, remoteIds.count)])
        }

        try await withThrowingTaskGroup(of: [String: Result<Data, OutlookGraphError>].self) { group in
            var nextChunk = 0
            func launch() {
                let ids = chunks[nextChunk]
                nextChunk += 1
                group.addTask { try await client.batchRawMessages(ids: ids) }
            }
            for _ in 0..<min(Self.downloadConcurrency, chunks.count) { launch() }

            while let batchResults = try await group.next() {
                if nextChunk < chunks.count { launch() }
                let (bodies, doneIds) = try await Task.detached(priority: .utility) {
                    var workerBodies: [MailStore.PendingBody] = []
                    var workerDone: [Int64] = []
                    for (remoteId, outcome) in batchResults {
                        guard case .success(let raw) = outcome, let localId = idsByRemote[remoteId] else { continue }
                        let blobId = blobsByRemote[remoteId] ?? remoteId
                        try store.blobs.write(raw, accountId: accountId, blobId: blobId)
                        let (body, parts) = BodyStructure.render(raw: raw, blobId: blobId)
                        workerBodies.append(MailStore.PendingBody(messageId: localId, body: body, parts: parts))
                        workerDone.append(localId)
                    }
                    return (workerBodies, workerDone)
                }.value
                if !bodies.isEmpty { try await store.saveBodiesAsync(bodies, markDownloaded: true) }
                let marked = Set(bodies.map(\.messageId))
                let extraDone = doneIds.filter { !marked.contains($0) }
                if !extraDone.isEmpty { try store.setDownloadState(1, messageIds: extraDone) }
            }
        }
    }

    public func downloadNextBatch(
        limit: Int = 200,
        onBatch: @escaping @Sendable () async -> Void = {}
    ) async throws -> JMAPAccountSync.DownloadBatchResult {
        let pending = try store.pendingDownloads(accountId: account.id, limit: limit)
        guard !pending.isEmpty else { return .init(processed: 0, failed: 0) }

        var alreadyOnDisk: [MailStore.PendingDownload] = []
        var toFetch: [MailStore.PendingDownload] = []
        for item in pending {
            if store.blobs.contains(accountId: account.id, blobId: item.blobId) {
                alreadyOnDisk.append(item)
            } else {
                toFetch.append(item)
            }
        }

        var failed: [Int64] = []
        let store = self.store
        let accountId = self.account.id

        if !alreadyOnDisk.isEmpty {
            let bodies = await Task.detached(priority: .utility) {
                alreadyOnDisk.compactMap { item -> MailStore.PendingBody? in
                    guard !item.hasBody, let raw = store.blobs.read(accountId: accountId, blobId: item.blobId) else { return nil }
                    let (body, parts) = BodyStructure.render(raw: raw, blobId: item.blobId)
                    return MailStore.PendingBody(messageId: item.id, body: body, parts: parts)
                }
            }.value
            if !bodies.isEmpty { try await store.saveBodiesAsync(bodies, markDownloaded: true) }
            let marked = Set(bodies.map(\.messageId))
            let extraDone = alreadyOnDisk.map(\.id).filter { !marked.contains($0) }
            if !extraDone.isEmpty { try store.setDownloadState(1, messageIds: extraDone) }
        }

        if !toFetch.isEmpty {
            let client = self.client
            let chunks = stride(from: 0, to: toFetch.count, by: OutlookGraphClient.rawBatchSize).map {
                Array(toFetch[$0..<min($0 + OutlookGraphClient.rawBatchSize, toFetch.count)])
            }
            // Pipeline up to 4 concurrent $batch requests (each up to 10 raw messages), immediately
            // launching the next $batch before local gzip/MIME/SQLite work on the completed chunk.
            try await withThrowingTaskGroup(of: ([MailStore.PendingDownload], [String: Result<Data, OutlookGraphError>]).self) { group in
                var nextChunk = 0
                func launch() {
                    let items = chunks[nextChunk]
                    nextChunk += 1
                    group.addTask { (items, try await client.batchRawMessages(ids: items.map(\.remoteId))) }
                }
                for _ in 0..<min(Self.downloadConcurrency, chunks.count) { launch() }

                while let (items, batchResults) = try await group.next() {
                    if nextChunk < chunks.count { launch() }
                    let (storedIds, chunkFailed, pendingBodies) = try await Task.detached(priority: .utility) {
                        var stored: [Int64] = []
                        var missing: [Int64] = []
                        var bodies: [MailStore.PendingBody] = []
                        stored.reserveCapacity(items.count)
                        for item in items {
                            switch batchResults[item.remoteId] {
                            case .success(let raw):
                                try store.blobs.write(raw, accountId: accountId, blobId: item.blobId)
                                if !item.hasBody {
                                    let (body, parts) = BodyStructure.render(raw: raw, blobId: item.blobId)
                                    bodies.append(MailStore.PendingBody(messageId: item.id, body: body, parts: parts))
                                }
                                stored.append(item.id)
                            case .failure(.notFound), nil:
                                missing.append(item.id)
                            case .failure(let error):
                                throw error
                            }
                        }
                        return (stored, missing, bodies)
                    }.value
                    if !pendingBodies.isEmpty {
                        try await store.saveBodiesAsync(pendingBodies, markDownloaded: true)
                    }
                    let marked = Set(pendingBodies.map(\.messageId))
                    let extraDone = storedIds.filter { !marked.contains($0) }
                    if !extraDone.isEmpty { try store.setDownloadState(1, messageIds: extraDone) }
                    failed += chunkFailed
                    await onBatch()
                }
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
                throw OutlookGraphError.notFound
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
        let data = try await client.rawMessage(id: remoteId)
        try store.blobs.write(data, accountId: account.id, blobId: blobId)
        return data
    }

    // MARK: Mutations

    public func update(remoteIds: [String], patch: [String: JSONValue]) async throws {
        guard !remoteIds.isEmpty else { return }
        var isRead: Bool?
        var isFlagged: Bool?
        var moveTarget: String?
        var copyTargets: [String] = []
        var removeFolders: [String] = []

        for (key, value) in patch {
            let on = value.boolValue == true
            if key == "keywords/$seen" {
                isRead = on
            } else if key == "keywords/$flagged" {
                isFlagged = on
            } else if key == "mailboxIds" {
                let targets = (value.objectValue ?? [:]).filter { $0.value.boolValue == true }.keys
                moveTarget = targets.first
                copyTargets.append(contentsOf: targets.dropFirst())
            } else if key.hasPrefix("mailboxIds/") {
                let folder = String(key.dropFirst("mailboxIds/".count))
                if on { copyTargets.append(folder) } else { removeFolders.append(folder) }
            }
        }

        if isRead != nil || isFlagged != nil {
            try await client.batchUpdateMessages(ids: remoteIds, isRead: isRead, isFlagged: isFlagged)
        }
        for target in copyTargets {
            try await client.batchCopyMessages(ids: remoteIds, toFolder: target)
        }
        if let moveTarget {
            try await client.batchMoveMessages(ids: remoteIds, toFolder: moveTarget)
        } else if !removeFolders.isEmpty {
            // Outlook messages live in a single folder: removing from their folder deletes them.
            try await client.batchDeleteMessages(ids: remoteIds)
        }
    }

    public func destroy(remoteIds: [String]) async throws {
        guard !remoteIds.isEmpty else { return }
        try await client.batchDeleteMessages(ids: remoteIds)
    }

    public func restore(remoteIds: [String]) async throws {
        var updates: [String: (keywords: Set<String>, mailboxes: Set<String>)] = [:]
        for id in remoteIds {
            guard let msg = try? await client.message(id: id), let folder = msg.parentFolderId else { continue }
            updates[id] = (Set(Self.keywords(for: msg)), [folder])
        }
        if !updates.isEmpty {
            try store.setKeywordsAndMailboxes(accountId: account.id, updates)
        }
    }

    // MARK: Mailbox CRUD

    public func createMailbox(
        name: String, role: String?, parentRemoteId: String? = nil, replacing pending: String? = nil
    ) async throws {
        let created = try await client.createFolder(name: name, parentId: parentRemoteId)
        if let pending {
            try store.confirmPendingMailbox(accountId: account.id, pendingRemoteId: pending, remoteId: created.id)
        }
        storedFolderSignature = nil
        _ = try await syncFolders()
    }

    public func renameMailbox(remoteId: String, to name: String) async throws {
        if isSystemFolder(remoteId) {
            throw JMAPAccountSync.MailboxRefused(reason: "This Outlook system mailbox can’t be renamed.")
        }
        try await client.renameFolder(id: remoteId, to: name)
        storedFolderSignature = nil
        _ = try await syncFolders()
    }

    public func deleteMailboxes(remoteIds: [String]) async throws {
        var refused: Error?
        for id in remoteIds where refused == nil {
            do {
                if isSystemFolder(id) {
                    throw JMAPAccountSync.MailboxRefused(reason: "This Outlook system mailbox can’t be deleted.")
                }
                try await client.deleteFolder(id: id)
                try store.setSyncState(nil, accountId: account.id, type: deltaKey(id))
            } catch {
                refused = error
            }
        }
        storedFolderSignature = nil
        _ = try await syncFolders()
        if let refused { throw refused }
    }

    public func importMessage(_ raw: Data, mailboxRemoteId: String, keywords: [String], receivedAt: Date) async throws {
        let id = try await client.createMIMEMessage(raw, inFolder: mailboxRemoteId)
        let isRead = keywords.contains("$seen")
        let isFlagged = keywords.contains("$flagged")
        if isRead || isFlagged {
            try? await client.updateMessage(id: id, isRead: isRead, isFlagged: isFlagged)
        }
    }

    // MARK: Sending & Drafts

    /// Sends a message via Microsoft Graph `/me/sendMail` (MIME). Graph saves a copy in Sent Items automatically.
    public func send(_ message: OutgoingMessage, replacingDrafts: [String] = []) async throws {
        let attachments = try await outgoingAttachments(message)
        // Graph's MIME /sendMail reads To, Cc, and Bcc from the MIME headers and strips Bcc on delivery.
        let raw = OutgoingMIME.message(message, attachments: attachments, bcc: true)
        try await client.sendMIME(raw)
        do {
            try await destroyDrafts(replacingDrafts)
        } catch {
            syncLog.error("Sent, but its drafts stay: \(ErrorText.technical(error), privacy: .public)")
        }
    }

    public func saveDraft(_ message: OutgoingMessage, replacing old: [String]) async throws -> String {
        let attachments = try await outgoingAttachments(message)
        let raw = OutgoingMIME.message(message, attachments: attachments, bcc: true, asDraft: true)
        let draftsBox = try store.mailbox(accountId: account.id, role: "drafts")?.remoteId
        let remoteId = try await client.createMIMEMessage(raw, inFolder: draftsBox)

        let mime = MIMEPart.parse(raw)
        let structure = BodyStructure(mime)
        let (body, parts) = structure.render(blobId: remoteId)
        try store.blobs.write(raw, accountId: account.id, blobId: remoteId)
        if let draftsBox {
            let msg = OutlookGraphClient.Message(
                id: remoteId, parentFolderId: draftsBox,
                subject: message.subject, bodyPreview: GmailAccountSync.preview(body.text ?? ""),
                receivedDateTime: Date(), sentDateTime: Date(),
                isRead: true, isDraft: true, isFlagged: false, hasAttachments: structure.hasAttachment,
                from: message.from.email.map { .init(name: message.from.name, address: $0) },
                toRecipients: message.to.compactMap { e in e.email.map { .init(name: e.name, address: $0) } },
                ccRecipients: message.cc.compactMap { e in e.email.map { .init(name: e.name, address: $0) } },
                bccRecipients: message.bcc.compactMap { e in e.email.map { .init(name: e.name, address: $0) } })
            try store.upsertMessages(accountId: account.id, [Self.incoming(msg, folderId: draftsBox)])
            if let localId = try store.messageIDsByRemoteID(accountId: account.id, remoteIds: [remoteId])[remoteId] {
                try store.saveBody(messageId: localId, body, parts: parts)
                try store.setDownloadState(1, messageIds: [localId])
            }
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
        try await client.sendMIME(Data(resent.utf8) + raw)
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

    // MARK: Helpers

    private func isSystemFolder(_ folderId: String) -> Bool {
        knownFolders.first(where: { $0.id == folderId })?.role != nil
    }

    static func orderedForSync(_ folders: [OutlookGraphClient.MailFolder]) -> [OutlookGraphClient.MailFolder] {
        folders.sorted { a, b in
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
            return oa != ob ? oa < ob : a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
    }

    static func keywords(for message: OutlookGraphClient.Message) -> [String] {
        var result: [String] = []
        if message.isRead == true { result.append("$seen") }
        if message.isFlagged == true { result.append("$flagged") }
        if message.isDraft == true { result.append("$draft") }
        return result
    }

    static func incoming(_ message: OutlookGraphClient.Message, folderId: String) -> IncomingMessage {
        var addresses: [IncomingMessage.Address] = []
        if let from = message.from {
            addresses.append(.init(role: .from, name: from.name, email: from.address.lowercased()))
        }
        if let sender = message.sender {
            addresses.append(.init(role: .sender, name: sender.name, email: sender.address.lowercased()))
        }
        for r in message.toRecipients { addresses.append(.init(role: .to, name: r.name, email: r.address.lowercased())) }
        for r in message.ccRecipients { addresses.append(.init(role: .cc, name: r.name, email: r.address.lowercased())) }
        for r in message.bccRecipients { addresses.append(.init(role: .bcc, name: r.name, email: r.address.lowercased())) }
        for r in message.replyTo { addresses.append(.init(role: .replyTo, name: r.name, email: r.address.lowercased())) }

        let msgId = message.internetMessageId.flatMap { MailHeaders.messageIds($0).first }
        let threadId = message.conversationId ?? msgId ?? message.id
        let receivedAt = message.receivedDateTime ?? message.sentDateTime ?? Date()

        return IncomingMessage(
            remoteId: message.id,
            threadId: threadId,
            blobId: message.id,
            mailboxRemoteIds: [folderId],
            keywords: keywords(for: message),
            size: 0,
            receivedAt: receivedAt,
            sentAt: message.sentDateTime,
            messageIdHeader: msgId,
            inReplyTo: nil,
            subject: message.subject.trimmingCharacters(in: .whitespacesAndNewlines),
            preview: message.bodyPreview,
            hasAttachment: message.hasAttachments ?? false,
            addresses: addresses,
            references: [],
            sentZone: message.sentDateTime == nil ? nil : 0)
    }
}

private actor ProgressCounter {
    private var total = 0
    func add(_ delta: Int) -> Int {
        total += delta
        return total
    }
}

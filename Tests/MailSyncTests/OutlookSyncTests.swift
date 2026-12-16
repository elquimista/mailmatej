import Foundation
import IMAPKit
import JMAPKit
import MailStore
import Testing
@testable import MailSync

@Suite struct OutlookSyncTests {
    private func makeStore() throws -> MailStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mmj-outlook-test-\(UUID().uuidString)", isDirectory: true)
        return try MailStore(directory: dir)
    }

    @Test func graphJSONParsingHandlesDeltaMessagesAndRemovals() throws {
        let json = Data(#"""
        {
          "value": [
            {
              "id": "M1",
              "parentFolderId": "F_INBOX",
              "conversationId": "CONV_1",
              "subject": "Quarterly Review",
              "bodyPreview": "Hi team",
              "receivedDateTime": "2026-12-15T10:30:00Z",
              "sentDateTime": "2026-12-15T10:29:55.123Z",
              "isRead": false,
              "isDraft": false,
              "hasAttachments": true,
              "internetMessageId": "<q1@contoso.com>",
              "flag": { "flagStatus": "flagged" },
              "from": { "emailAddress": { "name": "Bob", "address": "bob@contoso.com" } },
              "toRecipients": [ { "emailAddress": { "name": "Alice", "address": "alice@outlook.com" } } ]
            },
            {
              "id": "M_OLD",
              "@removed": { "reason": "deleted" }
            }
          ],
          "@odata.deltaLink": "https://graph.microsoft.com/v1.0/me/mailFolders/F_INBOX/messages/delta?$deltatoken=tok1"
        }
        """#.utf8)
        let page = try OutlookGraphClient.parseDeltaPage(json, folderId: "F_INBOX")
        #expect(page.messages.count == 1)
        #expect(page.removedIds == ["M_OLD"])
        #expect(page.deltaLink?.contains("$deltatoken=tok1") == true)
        let m = page.messages[0]
        #expect(m.id == "M1")
        #expect(m.subject == "Quarterly Review")
        #expect(m.isRead == false && m.isFlagged == true && m.hasAttachments == true)
        #expect(m.from?.address == "bob@contoso.com" && m.from?.name == "Bob")
        #expect(m.toRecipients.map(\.address) == ["alice@outlook.com"])
        #expect(m.receivedDateTime != nil && m.sentDateTime != nil)
    }

    @Test func initialSyncDeltaUpdatesMovesDownloadsAndExpiredDeltaRecovery() async throws {
        let store = try makeStore()
        let account = AccountRecord(
            name: "Outlook", kind: AccountRecord.outlookKind,
            sessionURL: "https://graph.microsoft.com/v1.0/me",
            username: "alice@outlook.com", authKind: .bearer,
            fullName: "Alice", emailAddresses: "alice@outlook.com")
        try store.save(account)

        let mock = MockOutlookGraph()
        await mock.setupDefaultFolders()
        let raw1 = Data("From: Bob <bob@example.com>\r\nTo: alice@outlook.com\r\nSubject: Hello\r\nDate: Tue, 15 Dec 2026 10:00:00 +0000\r\nMessage-ID: <m1@example.com>\r\n\r\nBody one\r\n".utf8)
        let raw2 = Data("From: Carol <carol@example.com>\r\nTo: alice@outlook.com\r\nSubject: Follow up\r\nDate: Tue, 15 Dec 2026 10:05:00 +0000\r\nMessage-ID: <m2@example.com>\r\n\r\nBody two\r\n".utf8)
        await mock.addMessage(
            id: "MSG1", folderId: "F_INBOX", subject: "Hello",
            from: .init(name: "Bob", address: "bob@example.com"), isRead: false, isFlagged: false, raw: raw1)
        await mock.addMessage(
            id: "MSG2", folderId: "F_INBOX", subject: "Follow up",
            from: .init(name: "Carol", address: "carol@example.com"), isRead: true, isFlagged: false, raw: raw2)

        let engine = OutlookAccountSync(account: account, client: mock, store: store)

        // 1. Initial sync brings in folders (with roles) and messages without triggering arrived rules.
        let r1 = try await engine.sync()
        #expect(r1.created == 2)
        #expect(r1.arrived.isEmpty)
        let boxes = try store.mailboxes()
        #expect(boxes.first(where: { $0.remoteId == "F_INBOX" })?.role == "inbox")
        #expect(boxes.first(where: { $0.remoteId == "F_ARCHIVE" })?.role == "archive")
        #expect(boxes.first(where: { $0.remoteId == "F_JUNK" })?.role == "junk")

        // 2. Full download stores raw .eml.gz blobs and parses bodies.
        let dl = try await engine.downloadNextBatch()
        #expect(dl.processed == 2 && dl.failed == 0)
        #expect(store.blobs.contains(accountId: account.id, blobId: "MSG1"))
        #expect(store.blobs.contains(accountId: account.id, blobId: "MSG2"))

        // 3. Incremental delta: sparse flag update on MSG1, external move of MSG2 (Inbox -> Archive), new arrival MSG3.
        let raw3 = Data("From: Dan <dan@example.com>\r\nTo: alice@outlook.com\r\nSubject: Fresh\r\nMessage-ID: <m3@example.com>\r\n\r\nHi\r\n".utf8)
        await mock.enqueueSparseUpdate(folderId: "F_INBOX", id: "MSG1", isRead: true, isFlagged: true)
        await mock.externalMove(id: "MSG2", from: "F_INBOX", to: "F_ARCHIVE")
        await mock.addMessage(
            id: "MSG3", folderId: "F_INBOX", subject: "Fresh",
            from: .init(name: "Dan", address: "dan@example.com"), isRead: false, isFlagged: false, raw: raw3)

        let r2 = try await engine.sync()
        #expect(r2.arrived == ["MSG3"])
        #expect(r2.destroyed == 0)
        let states = try store.keywordsAndMailboxes(accountId: account.id, remoteIds: ["MSG1", "MSG2"])
        #expect(states["MSG1"]?.keywords.contains("$seen") == true)
        #expect(states["MSG1"]?.keywords.contains("$flagged") == true)
        // Sparse update must NOT have clobbered MSG1's subject or blob!
        let msg1Id = try #require(try store.messageIDsByRemoteID(accountId: account.id, remoteIds: ["MSG1"])["MSG1"])
        #expect(try store.detail(id: msg1Id)?.subject == "Hello")
        #expect(store.blobs.contains(accountId: account.id, blobId: "MSG1"))
        // MSG2 moved cleanly to Archive and kept its blob!
        #expect(states["MSG2"]?.mailboxes == ["F_ARCHIVE"])
        #expect(store.blobs.contains(accountId: account.id, blobId: "MSG2"))

        // 4. Permanent deletion in delta destroys local message.
        await mock.externalDelete(id: "MSG3", from: "F_INBOX")
        let r3 = try await engine.sync()
        #expect(r3.destroyed == 1)
        #expect(try store.messageIDsByRemoteID(accountId: account.id, remoteIds: ["MSG3"])["MSG3"] == nil)

        // 5. Delta expired (410 Gone) recovers cleanly without throwing.
        await mock.expireDelta(for: "F_INBOX")
        _ = try await engine.sync()
        #expect(try store.messageIDsByRemoteID(accountId: account.id, remoteIds: ["MSG1"])["MSG1"] != nil)
    }

    @Test func mutationsDraftsSendAndFolderProtection() async throws {
        let store = try makeStore()
        let account = AccountRecord(
            name: "Outlook", kind: AccountRecord.outlookKind,
            sessionURL: "https://graph.microsoft.com/v1.0/me",
            username: "alice@outlook.com", authKind: .bearer,
            fullName: "Alice", emailAddresses: "alice@outlook.com")
        try store.save(account)

        let mock = MockOutlookGraph()
        await mock.setupDefaultFolders()
        let raw = Data("From: Bob <bob@example.com>\r\nTo: alice@outlook.com\r\nSubject: Action\r\nMessage-ID: <a1@example.com>\r\n\r\nTest\r\n".utf8)
        await mock.addMessage(id: "M1", folderId: "F_INBOX", subject: "Action", from: .init(address: "bob@example.com"), isRead: false, isFlagged: false, raw: raw)

        let engine = OutlookAccountSync(account: account, client: mock, store: store)
        _ = try await engine.sync()

        // Flag + move via patch.
        try await engine.update(remoteIds: ["M1"], patch: [
            "keywords/$seen": .bool(true),
            "keywords/$flagged": .bool(true),
            "mailboxIds": .object(["F_ARCHIVE": .bool(true)]),
        ])
        let movedTarget = await mock.movedTo["M1"]
        let flags = await mock.updatedFlags["M1"]
        #expect(movedTarget == "F_ARCHIVE")
        #expect(flags?.isRead == true)
        #expect(flags?.isFlagged == true)

        // Save draft -> load draft -> send replacing draft.
        var outgoing = OutgoingMessage(
            identityId: "alice@outlook.com",
            from: EmailAddress(name: "Alice", email: "alice@outlook.com"),
            to: [EmailAddress(name: "Bob", email: "bob@example.com")],
            cc: [], bcc: [EmailAddress(name: nil, email: "hidden@example.com")],
            subject: "Graph Draft", text: "Hello **Graph**")
        outgoing.draftFormat = "markdown"
        let draftId = try await engine.saveDraft(outgoing, replacing: [])
        let loaded = try await engine.loadDraft(remoteId: draftId)
        #expect(loaded.subject == "Graph Draft")
        #expect(loaded.isMarkdown)
        #expect(loaded.bcc.map(\.email) == ["hidden@example.com"])

        try await engine.send(outgoing, replacingDrafts: [draftId])
        #expect(await mock.sentMIME.count == 1)
        #expect(await mock.deletedIds.contains(draftId))

        // System folders cannot be renamed or deleted; user folders can.
        await #expect(throws: JMAPAccountSync.MailboxRefused.self) {
            try await engine.renameMailbox(remoteId: "F_INBOX", to: "Mail")
        }
        await #expect(throws: JMAPAccountSync.MailboxRefused.self) {
            try await engine.deleteMailboxes(remoteIds: ["F_TRASH"])
        }
        try await engine.createMailbox(name: "Projects", role: nil)
        let createdBox = try #require((try store.mailboxes()).first { $0.name == "Projects" })
        try await engine.renameMailbox(remoteId: createdBox.remoteId, to: "Work")
        #expect((try store.mailboxes()).contains { $0.name == "Work" })
        try await engine.deleteMailboxes(remoteIds: [createdBox.remoteId])
        #expect(!(try store.mailboxes()).contains { $0.name == "Work" })

        // Friendly error formatting for Graph errors.
        #expect(ErrorText.isUnreachable(OutlookGraphError.rateLimited(retryAfter: 5)))
        #expect(ErrorText.friendly(OutlookGraphError.http(403, "AccessDenied")).contains("Mail.ReadWrite"))
    }

    @Test func hidesOutboxAndConversationHistory() async throws {
        let store = try makeStore()
        let account = AccountRecord(
            name: "Outlook", kind: AccountRecord.outlookKind,
            sessionURL: "https://graph.microsoft.com/v1.0/me",
            username: "alice@outlook.com", authKind: .bearer,
            fullName: "Alice", emailAddresses: "alice@outlook.com")
        try store.save(account)

        let mock = MockOutlookGraph()
        await mock.setupDefaultFolders()
        await mock.addFolder(OutlookGraphClient.MailFolder(id: "F_OUTBOX", displayName: "Outbox", totalItemCount: 2))
        await mock.addFolder(OutlookGraphClient.MailFolder(id: "F_CONV", displayName: "Conversation History", totalItemCount: 5))
        await mock.addFolder(OutlookGraphClient.MailFolder(id: "F_CONV_CHILD", displayName: "Sub", parentFolderId: "F_CONV"))
        await mock.addFolder(OutlookGraphClient.MailFolder(id: "F_WORK", displayName: "Work"))
        await mock.addFolder(OutlookGraphClient.MailFolder(id: "F_WORK_CONV", displayName: "Conversation History", parentFolderId: "F_WORK"))

        let engine = OutlookAccountSync(account: account, client: mock, store: store)
        _ = try await engine.sync()

        let remoteIds = Set((try store.mailboxes()).map(\.remoteId))
        #expect(!remoteIds.contains("F_OUTBOX"))
        #expect(!remoteIds.contains("F_CONV"))
        #expect(!remoteIds.contains("F_CONV_CHILD"))
        #expect(remoteIds.contains("F_INBOX"))
        #expect(remoteIds.contains("F_WORK"))
        #expect(remoteIds.contains("F_WORK_CONV"))

        // Well-known ID matching also hides localized names.
        let localizedOutbox = OutlookGraphClient.MailFolder(id: "F_LOCAL_OUTBOX", displayName: "Postausgang")
        #expect(OutlookGraphClient.isHiddenTopLevelFolder(localizedOutbox, hiddenIds: ["F_LOCAL_OUTBOX"]))
    }

    @Test func graphBatchParsingDownloadsAndBulkMutations() async throws {
        // 1. Parse Microsoft Graph $batch JSON response (Base64-encoded /$value, 404, 429 error detail).
        let mimeText = "From: Bob <bob@contoso.com>\r\nSubject: Batch\r\n\r\nHello batch\r\n"
        let b64 = Data(mimeText.utf8).base64EncodedString()
        let batchJSON = Data(#"""
        {
          "responses": [
            { "id": "0", "status": 200, "body": "\#(b64)" },
            { "id": "1", "status": 404, "body": { "error": { "code": "ErrorItemNotFound", "message": "Gone" } } },
            { "id": "2", "status": 429, "body": { "error": { "code": "ApplicationThrottled", "message": "Slow down" } } }
          ]
        }
        """#.utf8)
        let parsed = try OutlookGraphClient.parseBatchResponses(batchJSON)
        #expect(parsed.count == 3)
        #expect(parsed[0].status == 200 && parsed[0].rawBody == Data(mimeText.utf8))
        #expect(parsed[1].status == 404 && parsed[1].rawBody == nil && parsed[1].errorDetail.contains("ErrorItemNotFound"))
        #expect(parsed[2].status == 429 && parsed[2].errorDetail.contains("ApplicationThrottled"))

        // 2. Pipelined $batch downloads report per-chunk progress and bulk mutations use batch calls.
        let store = try makeStore()
        let account = AccountRecord(
            name: "Outlook Batch", kind: AccountRecord.outlookKind,
            sessionURL: "https://graph.microsoft.com/v1.0/me",
            username: "alice@outlook.com", authKind: .bearer,
            fullName: "Alice", emailAddresses: "alice@outlook.com")
        try store.save(account)

        let mock = MockOutlookGraph()
        await mock.setupDefaultFolders()
        for i in 1...25 {
            let raw = Data("From: s\(i)@example.com\r\nTo: alice@outlook.com\r\nSubject: Msg \(i)\r\nMessage-ID: <b\(i)@example.com>\r\n\r\nBody \(i)\r\n".utf8)
            await mock.addMessage(
                id: "B\(i)", folderId: i <= 15 ? "F_INBOX" : "F_ARCHIVE", subject: "Msg \(i)",
                from: .init(address: "s\(i)@example.com"), isRead: false, isFlagged: false, raw: raw)
        }

        let engine = OutlookAccountSync(account: account, client: mock, store: store)
        let synced = try await engine.sync()
        #expect(synced.created == 25)

        actor Counter {
            var value = 0
            func inc() { value += 1 }
        }
        let callbacks = Counter()
        let dl = try await engine.downloadNextBatch(limit: 25) { await callbacks.inc() }
        #expect(dl.processed == 25 && dl.failed == 0)
        // 25 messages / rawBatchSize(10) = 3 chunks -> 3 batchRawMessages calls & 3 onBatch callbacks.
        #expect(await mock.batchRawCalls == 3)
        #expect(await callbacks.value == 3)
        let progress = try store.downloadProgress(accountId: account.id)
        #expect(progress.downloaded == 25 && progress.total == 25)

        let ids = (1...25).map { "B\($0)" }
        try await engine.update(remoteIds: ids, patch: [
            "keywords/$seen": .bool(true),
            "mailboxIds": .object(["F_ARCHIVE": .bool(true)]),
        ])
        #expect(await mock.batchUpdateCalls == 1)
        #expect(await mock.batchMoveCalls == 1)
        #expect(await mock.movedTo.count == 25)

        try await engine.destroy(remoteIds: ids)
        #expect(await mock.batchDeleteCalls == 1)
        #expect(await mock.deletedIds.count == 25)
    }
}

// MARK: - Mock Graph API

private actor MockOutlookGraph: OutlookGraphAPI {
    var folders: [String: OutlookGraphClient.MailFolder] = [:]
    var messagesByFolder: [String: [String: OutlookGraphClient.Message]] = [:]
    var rawById: [String: Data] = [:]
    var pendingDeltaMessages: [String: [OutlookGraphClient.Message]] = [:]
    var pendingDeltaRemovals: [String: [String]] = [:]
    var expiredDeltas: Set<String> = []

    var updatedFlags: [String: (isRead: Bool?, isFlagged: Bool?)] = [:]
    var movedTo: [String: String] = [:]
    var deletedIds: Set<String> = []
    var sentMIME: [Data] = []
    var batchRawCalls = 0
    var batchUpdateCalls = 0
    var batchMoveCalls = 0
    var batchDeleteCalls = 0
    private var nextId = 100

    func setupDefaultFolders() {
        let defs: [(String, String, String)] = [
            ("F_INBOX", "Inbox", "inbox"),
            ("F_DRAFTS", "Drafts", "drafts"),
            ("F_SENT", "Sent Items", "sent"),
            ("F_ARCHIVE", "Archive", "archive"),
            ("F_JUNK", "Junk Email", "junk"),
            ("F_TRASH", "Deleted Items", "trash"),
        ]
        for (id, name, role) in defs {
            folders[id] = OutlookGraphClient.MailFolder(id: id, displayName: name, role: role)
            messagesByFolder[id] = [:]
        }
    }

    func addFolder(_ folder: OutlookGraphClient.MailFolder) {
        folders[folder.id] = folder
        messagesByFolder[folder.id] = [:]
    }

    func addMessage(
        id: String, folderId: String, subject: String, from: OutlookGraphClient.Recipient?,
        isRead: Bool, isFlagged: Bool, raw: Data
    ) {
        let msg = OutlookGraphClient.Message(
            id: id, parentFolderId: folderId, conversationId: "C_\(id)",
            subject: subject, bodyPreview: "preview", receivedDateTime: Date(), sentDateTime: Date(),
            isRead: isRead, isDraft: false, isFlagged: isFlagged, hasAttachments: false,
            internetMessageId: "<\(id)@example.com>", from: from)
        messagesByFolder[folderId, default: [:]][id] = msg
        rawById[id] = raw
        pendingDeltaMessages[folderId, default: []].append(msg)
    }

    func enqueueSparseUpdate(folderId: String, id: String, isRead: Bool?, isFlagged: Bool?) {
        let sparse = OutlookGraphClient.Message(id: id, parentFolderId: folderId, isRead: isRead, isFlagged: isFlagged)
        pendingDeltaMessages[folderId, default: []].append(sparse)
        if var existing = messagesByFolder[folderId]?[id] {
            if let isRead { existing.isRead = isRead }
            if let isFlagged { existing.isFlagged = isFlagged }
            messagesByFolder[folderId]?[id] = existing
        }
    }

    func externalMove(id: String, from: String, to: String) {
        guard var msg = messagesByFolder[from]?.removeValue(forKey: id) else { return }
        msg.parentFolderId = to
        messagesByFolder[to, default: [:]][id] = msg
        pendingDeltaRemovals[from, default: []].append(id)
        pendingDeltaMessages[to, default: []].append(msg)
    }

    func externalDelete(id: String, from: String) {
        messagesByFolder[from]?.removeValue(forKey: id)
        pendingDeltaRemovals[from, default: []].append(id)
    }

    func expireDelta(for folderId: String) {
        expiredDeltas.insert(folderId)
    }

    func profile() async throws -> OutlookGraphClient.Profile {
        .init(email: "alice@outlook.com", displayName: "Alice")
    }

    func listFolders() async throws -> [OutlookGraphClient.MailFolder] {
        Array(folders.values)
    }

    func deltaMessages(folderId: String, deltaLink: String?) async throws -> OutlookGraphClient.DeltaPage {
        if deltaLink != nil && expiredDeltas.remove(folderId) != nil {
            throw OutlookGraphError.deltaExpired
        }
        if deltaLink == nil {
            pendingDeltaMessages[folderId] = []
            pendingDeltaRemovals[folderId] = []
            return OutlookGraphClient.DeltaPage(
                messages: Array((messagesByFolder[folderId] ?? [:]).values),
                removedIds: [],
                deltaLink: "delta:\(folderId):v1")
        }
        let msgs = pendingDeltaMessages.removeValue(forKey: folderId) ?? []
        let removed = pendingDeltaRemovals.removeValue(forKey: folderId) ?? []
        return OutlookGraphClient.DeltaPage(
            messages: msgs, removedIds: removed, deltaLink: "delta:\(folderId):v2")
    }

    func message(id: String) async throws -> OutlookGraphClient.Message {
        for map in messagesByFolder.values {
            if let m = map[id] { return m }
        }
        throw OutlookGraphError.notFound
    }

    func rawMessage(id: String) async throws -> Data {
        guard let raw = rawById[id] else { throw OutlookGraphError.notFound }
        return raw
    }

    func updateMessage(id: String, isRead: Bool?, isFlagged: Bool?) async throws {
        updatedFlags[id] = (isRead, isFlagged)
    }

    @discardableResult
    func moveMessage(id: String, toFolder destinationId: String) async throws -> String {
        movedTo[id] = destinationId
        return id
    }

    @discardableResult
    func copyMessage(id: String, toFolder destinationId: String) async throws -> String {
        nextId += 1
        return "COPY_\(nextId)"
    }

    func deleteMessage(id: String) async throws {
        deletedIds.insert(id)
    }

    func sendMIME(_ raw: Data) async throws {
        sentMIME.append(raw)
    }

    func createMIMEMessage(_ raw: Data, inFolder folderId: String?) async throws -> String {
        nextId += 1
        let id = "DRAFT_\(nextId)"
        rawById[id] = raw
        return id
    }

    func createFolder(name: String, parentId: String?) async throws -> OutlookGraphClient.MailFolder {
        nextId += 1
        let folder = OutlookGraphClient.MailFolder(id: "F_USER_\(nextId)", displayName: name, parentFolderId: parentId)
        folders[folder.id] = folder
        return folder
    }

    func renameFolder(id: String, to name: String) async throws {
        folders[id]?.displayName = name
    }

    func deleteFolder(id: String) async throws {
        folders.removeValue(forKey: id)
    }

    func batchRawMessages(ids: [String]) async throws -> [String: Result<Data, OutlookGraphError>] {
        batchRawCalls += 1
        var results: [String: Result<Data, OutlookGraphError>] = [:]
        for id in ids {
            if let raw = rawById[id] { results[id] = .success(raw) } else { results[id] = .failure(.notFound) }
        }
        return results
    }

    func batchUpdateMessages(ids: [String], isRead: Bool?, isFlagged: Bool?) async throws {
        batchUpdateCalls += 1
        for id in ids { updatedFlags[id] = (isRead, isFlagged) }
    }

    func batchMoveMessages(ids: [String], toFolder destinationId: String) async throws {
        batchMoveCalls += 1
        for id in ids { movedTo[id] = destinationId }
    }

    func batchDeleteMessages(ids: [String]) async throws {
        batchDeleteCalls += 1
        for id in ids { deletedIds.insert(id) }
    }
}

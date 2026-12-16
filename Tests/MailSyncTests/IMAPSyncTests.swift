import Foundation
import IMAPKit
import JMAPKit
import MailStore
import Testing
@testable import MailSync

@Suite struct IMAPSyncTests {
    private func makeStore() throws -> MailStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mmj-imap-test-\(UUID().uuidString)", isDirectory: true)
        return try MailStore(directory: dir)
    }

    @Test func yahooConfigAndDomainDetection() {
        let yahoo = IMAPAccountConfig.yahoo
        #expect(yahoo.isYahoo)
        #expect(yahoo.autoSavesSent)
        #expect(yahoo.imapHost == "imap.mail.yahoo.com" && yahoo.imapPort == 993)
        #expect(yahoo.smtpHost == "smtp.mail.yahoo.com" && yahoo.smtpPort == 465)

        let roundTripped = IMAPAccountConfig(sessionURL: yahoo.sessionURL.absoluteString)
        #expect(roundTripped == yahoo)

        let generic = IMAPAccountConfig(imapHost: "imap.example.org", imapPort: 993, imapTLS: true, smtpHost: "smtp.example.org", smtpPort: 465, smtpTLS: true)
        #expect(!generic.isYahoo)
        #expect(!generic.autoSavesSent)
        #expect(IMAPAccountConfig(sessionURL: generic.sessionURL.absoluteString) == generic)

        #expect(IMAPAccountConfig.isYahooDomain("yahoo.com"))
        #expect(IMAPAccountConfig.isYahooDomain("yahoo.co.uk"))
        #expect(IMAPAccountConfig.isYahooDomain("ymail.com"))
        #expect(IMAPAccountConfig.isYahooDomain("rocketmail.com"))
        #expect(IMAPAccountConfig.isYahooDomain("myyahoo.com"))
        #expect(!IMAPAccountConfig.isYahooDomain("fastmail.com"))
        #expect(!IMAPAccountConfig.isYahooDomain("gmail.com"))

        // iCloud Mail preset uses implicit TLS for IMAP (993) and STARTTLS for SMTP (587), and appends Sent copies.
        let icloud = IMAPAccountConfig.iCloud
        #expect(icloud.isICloud)
        #expect(!icloud.autoSavesSent)
        #expect(icloud.imapHost == "imap.mail.me.com" && icloud.imapPort == 993 && icloud.imapSecurity == .tls)
        #expect(icloud.smtpHost == "smtp.mail.me.com" && icloud.smtpPort == 587 && icloud.smtpSecurity == .startTLS)
        #expect(IMAPAccountConfig(sessionURL: icloud.sessionURL.absoluteString) == icloud)
        #expect(IMAPAccountConfig.isICloudDomain("icloud.com"))
        #expect(IMAPAccountConfig.isICloudDomain("me.com"))
        #expect(IMAPAccountConfig.isICloudDomain("mac.com"))
        #expect(!IMAPAccountConfig.isICloudDomain("apple.com"))

        // IMAP STARTTLS on port 143 + SMTP STARTTLS on port 587 round-trip cleanly.
        let startTLS = IMAPAccountConfig(
            imapHost: "mail.corp.example", imapPort: 143, imapSecurity: .startTLS,
            smtpHost: "smtp.corp.example", smtpPort: 587, smtpSecurity: .startTLS)
        #expect(IMAPAccountConfig(sessionURL: startTLS.sessionURL.absoluteString) == startTLS)
    }

    @Test func initialSyncDownloadIncrementalAndExternalMoveWithEmailID() async throws {
        let store = try makeStore()
        let account = AccountRecord(
            name: "Yahoo Personal", kind: AccountRecord.imapKind,
            sessionURL: IMAPAccountConfig.yahoo.sessionURL.absoluteString,
            username: "alice@yahoo.com", authKind: .basic, fullName: "Alice", emailAddresses: "alice@yahoo.com")
        try store.save(account)

        let mockIMAP = MockIMAPServer()
        await mockIMAP.setupYahooFolders()
        let raw1 = Data("From: Bob <bob@example.com>\r\nTo: alice@yahoo.com\r\nSubject: Welcome\r\nDate: Tue, 15 Dec 2026 10:00:00 +0000\r\nMessage-ID: <m1@example.com>\r\n\r\nHello Alice!\r\n".utf8)
        let raw2 = Data("From: Promo <promo@shop.com>\r\nTo: alice@yahoo.com\r\nSubject: Deal\r\nDate: Tue, 15 Dec 2026 09:00:00 +0000\r\nMessage-ID: <m2@shop.com>\r\n\r\nSpam body\r\n".utf8)
        await mockIMAP.addMessage(folder: "INBOX", uid: 10, emailId: "YM1", flags: [], raw: raw1)
        await mockIMAP.addMessage(folder: "Bulk Mail", uid: 5, emailId: "YM2", flags: ["\\Seen"], raw: raw2)

        let mockSMTP = MockSMTPServer()
        let engine = IMAPAccountSync(
            account: account, config: .yahoo, store: store,
            makeIMAP: { mockIMAP }, makeSMTP: { mockSMTP })

        // 1. Initial sync populates mailboxes (with Bulk Mail mapped to junk) and headers.
        let r1 = try await engine.sync()
        #expect(r1.created == 2)
        #expect(r1.arrived.isEmpty)  // initial sync never triggers rules
        let mailboxes = try store.mailboxes()
        #expect(mailboxes.first(where: { $0.remoteId == "Bulk Mail" })?.role == "junk")
        #expect(mailboxes.first(where: { $0.remoteId == "Draft" })?.role == "drafts")
        #expect(mailboxes.first(where: { $0.remoteId == "Archive" })?.role == "archive")
        // Regression check: Yahoo/IMAP accounts must not be returned as JMAP server-signature identities.
        #expect(try store.jmapIdentity(email: "alice@yahoo.com") == nil)

        // 2. Background full download downloads BOTH Inbox and Bulk Mail (matching JMAP/Gmail).
        let dl = try await engine.downloadNextBatch()
        #expect(dl.processed == 2 && dl.failed == 0)
        #expect(store.blobs.contains(accountId: account.id, blobId: "e_YM1"))
        #expect(store.blobs.contains(accountId: account.id, blobId: "e_YM2"))

        // 3. External move on Yahoo webmail (INBOX UID 10 -> Archive UID 20, same EMAILID YM1) + new arrival in INBOX.
        let raw3 = Data("From: Carol <carol@example.com>\r\nTo: alice@yahoo.com\r\nSubject: New mail\r\nDate: Tue, 15 Dec 2026 11:00:00 +0000\r\nMessage-ID: <m3@example.com>\r\n\r\nFresh!\r\n".utf8)
        await mockIMAP.externalMove(from: "INBOX", uid: 10, to: "Archive", newUID: 20, newFlags: ["\\Seen", "\\Flagged"])
        await mockIMAP.addMessage(folder: "INBOX", uid: 11, emailId: "YM3", flags: [], raw: raw3)

        let r2 = try await engine.sync()
        #expect(r2.arrived == ["e_YM3"])
        #expect(r2.destroyed == 0)
        // YM1 stayed stored with its downloaded blob and moved cleanly to Archive!
        #expect(store.blobs.contains(accountId: account.id, blobId: "e_YM1"))
        let ym1State = try store.keywordsAndMailboxes(accountId: account.id, remoteIds: ["e_YM1"])["e_YM1"]
        #expect(ym1State?.mailboxes == ["Archive"])
        #expect(ym1State?.keywords.contains("$seen") == true)
        #expect(ym1State?.keywords.contains("$flagged") == true)
    }

    @Test func yahooSendDoesNotDuplicateSentAndStripsBcc() async throws {
        let store = try makeStore()
        let account = AccountRecord(
            name: "Yahoo", kind: AccountRecord.imapKind,
            sessionURL: IMAPAccountConfig.yahoo.sessionURL.absoluteString,
            username: "alice@yahoo.com", authKind: .basic, fullName: "Alice", emailAddresses: "alice@yahoo.com")
        try store.save(account)

        let mockIMAP = MockIMAPServer()
        await mockIMAP.setupYahooFolders()
        let mockSMTP = MockSMTPServer()
        let engine = IMAPAccountSync(
            account: account, config: .yahoo, store: store,
            makeIMAP: { mockIMAP }, makeSMTP: { mockSMTP })
        _ = try await engine.sync()

        // Save a draft first, verify round-trip loadDraft.
        var draftMsg = OutgoingMessage(
            identityId: "alice@yahoo.com",
            from: EmailAddress(name: "Alice", email: "alice@yahoo.com"),
            to: [EmailAddress(name: nil, email: "bob@example.com")],
            cc: [], bcc: [EmailAddress(name: nil, email: "secret@example.com")],
            subject: "Draft Subject", text: "Hello **world**")
        draftMsg.draftFormat = "markdown"
        let draftId = try await engine.saveDraft(draftMsg, replacing: [])
        let loaded = try await engine.loadDraft(remoteId: draftId)
        #expect(loaded.subject == "Draft Subject")
        #expect(loaded.isMarkdown)
        #expect(loaded.bcc.map(\.email) == ["secret@example.com"])

        // Send replacing the draft.
        try await engine.send(draftMsg, replacingDrafts: [draftId])
        let sent = await mockSMTP.sent
        #expect(sent.count == 1)
        #expect(sent[0].from == "alice@yahoo.com")
        #expect(sent[0].to == ["bob@example.com", "secret@example.com"])
        let sentText = String(decoding: sent[0].raw, as: UTF8.self)
        #expect(!sentText.contains("Bcc:"))  // Bcc must never leak in headers over SMTP!
        // Yahoo auto-saves Sent server-side, so IMAP APPEND must NOT have been called for Sent.
        #expect(await mockIMAP.appendedFolders.filter { $0 == "Sent" }.isEmpty)
        // Draft was removed from Draft folder.
        #expect(await mockIMAP.uids(in: "Draft").isEmpty)
    }

    @Test func genericIMAPAppendsSentCopyAndLocalMoveUpdatesLocation() async throws {
        let store = try makeStore()
        let config = IMAPAccountConfig(imapHost: "imap.example.org", smtpHost: "smtp.example.org")
        let account = AccountRecord(
            name: "Work IMAP", kind: AccountRecord.imapKind,
            sessionURL: config.sessionURL.absoluteString,
            username: "alice@example.org", authKind: .basic, fullName: "Alice", emailAddresses: "alice@example.org")
        try store.save(account)

        let mockIMAP = MockIMAPServer()
        await mockIMAP.setupYahooFolders()
        let raw = Data("From: x@y.com\r\nTo: alice@example.org\r\nSubject: Move me\r\n\r\nHi\r\n".utf8)
        await mockIMAP.addMessage(folder: "INBOX", uid: 7, emailId: nil, flags: [], raw: raw)
        let mockSMTP = MockSMTPServer()
        let engine = IMAPAccountSync(
            account: account, config: config, store: store,
            makeIMAP: { mockIMAP }, makeSMTP: { mockSMTP })
        _ = try await engine.sync()

        let msgRemoteId = try #require(try store.remoteIDs(accountId: account.id).first)
        // Move locally via engine.update; verify COPYUID updates imap_location while keeping remoteId!
        try await engine.update(remoteIds: [msgRemoteId], patch: ["mailboxIds": .object(["Archive": .bool(true)])])
        let locs = try store.imapLocations(accountId: account.id, remoteIds: [msgRemoteId])
        #expect(locs.count == 1)
        #expect(locs[0].mailboxRemoteId == "Archive")
        #expect(locs[0].remoteId == msgRemoteId)

        // Follow-up flag mutation on the same remoteId succeeds in Archive!
        try await engine.update(remoteIds: [msgRemoteId], patch: ["keywords/$flagged": .bool(true)])
        let archiveFlags = await mockIMAP.flags(folder: "Archive", uid: locs[0].uid)
        #expect(archiveFlags.contains("\\Flagged"))

        // Generic IMAP DOES append a copy to Sent when sending.
        let out = OutgoingMessage(
            identityId: "alice@example.org",
            from: EmailAddress(name: "Alice", email: "alice@example.org"),
            to: [EmailAddress(name: nil, email: "bob@example.com")],
            cc: [], bcc: [], subject: "Hello", text: "Hi")
        try await engine.send(out)
        #expect(await mockIMAP.appendedFolders.contains("Sent"))
    }

    @Test func yahooFolderProtectionRedirectAndErrorText() async throws {
        let store = try makeStore()
        let account = AccountRecord(
            name: "Yahoo", kind: AccountRecord.imapKind,
            sessionURL: IMAPAccountConfig.yahoo.sessionURL.absoluteString,
            username: "alice@yahoo.com", authKind: .basic, fullName: "Alice", emailAddresses: "alice@yahoo.com")
        try store.save(account)

        let mockIMAP = MockIMAPServer()
        await mockIMAP.setupYahooFolders()
        let raw = Data("From: Bob <bob@example.com>\r\nTo: alice@yahoo.com\r\nSubject: Original\r\nMessage-ID: <orig@example.com>\r\n\r\nBody text\r\n".utf8)
        await mockIMAP.addMessage(folder: "INBOX", uid: 1, emailId: "YM99", flags: [], raw: raw)
        let mockSMTP = MockSMTPServer()
        let engine = IMAPAccountSync(
            account: account, config: .yahoo, store: store,
            makeIMAP: { mockIMAP }, makeSMTP: { mockSMTP })
        _ = try await engine.sync()

        // Yahoo system folders cannot be renamed, deleted, or nested inside.
        await #expect(throws: JMAPAccountSync.MailboxRefused.self) {
            try await engine.createMailbox(name: "Sub", role: nil, parentRemoteId: "INBOX")
        }
        await #expect(throws: JMAPAccountSync.MailboxRefused.self) {
            try await engine.renameMailbox(remoteId: "Bulk Mail", to: "Spam")
        }
        await #expect(throws: JMAPAccountSync.MailboxRefused.self) {
            try await engine.deleteMailboxes(remoteIds: ["Trash"])
        }

        // User folders can be created, renamed, and deleted.
        try await engine.createMailbox(name: "Projects", role: nil)
        #expect((try store.mailboxes()).contains { $0.remoteId == "Projects" })
        try await engine.renameMailbox(remoteId: "Projects", to: "Work")
        #expect((try store.mailboxes()).contains { $0.remoteId == "Work" })
        try await engine.deleteMailboxes(remoteIds: ["Work"])
        #expect(!(try store.mailboxes()).contains { $0.remoteId == "Work" })

        // Redirect prepends Resent- headers and sends via SMTP.
        try await engine.redirect(remoteId: "e_YM99", to: ["carol@example.com"], mailFrom: "alice@yahoo.com")
        let redirected = try #require(await mockSMTP.sent.last)
        #expect(redirected.to == ["carol@example.com"])
        let redirectedText = String(decoding: redirected.raw, as: UTF8.self)
        #expect(redirectedText.contains("Resent-From: alice@yahoo.com"))
        #expect(redirectedText.contains("Resent-To: carol@example.com"))

        // ErrorText recognizes IMAP/SMTP connection drops as unreachable (for change queue) and auth failures cleanly.
        #expect(ErrorText.isUnreachable(IMAPError.closed))
        #expect(ErrorText.isUnreachable(SMTPError.closed))
        #expect(!ErrorText.isUnreachable(IMAPError.signInRefused("invalid credentials")))
        #expect(ErrorText.friendly(IMAPError.signInRefused("AUTH")).contains("App-Specific Password"))
    }
}

// MARK: - Mocks

private actor MockSMTPServer: SMTPSession {
    struct Sent { var raw: Data; var from: String; var to: [String] }
    var sent: [Sent] = []

    func send(_ message: Data, from mailFrom: String, to recipients: [String]) async throws {
        sent.append(Sent(raw: message, from: mailFrom, to: recipients))
    }
}

private actor MockIMAPServer: IMAPSession {
    struct Stored {
        var uid: UInt32
        var emailId: String?
        var flags: Set<String>
        var raw: Data
        var modSeq: UInt64
    }

    struct Folder {
        var mailbox: IMAPClient.Mailbox
        var uidValidity: UInt32
        var nextUID: UInt32 = 1
        var highestModSeq: UInt64 = 1
        var messages: [UInt32: Stored] = [:]
    }

    var folders: [String: Folder] = [:]
    var currentFolder: String?
    var appendedFolders: [String] = []

    var supportsCondstore: Bool { true }
    var supportsMove: Bool { true }
    var supportsUIDPlus: Bool { true }
    var supportsObjectID: Bool { true }
    var supportsIdle: Bool { false }

    func setupYahooFolders() {
        let defs: [(String, String?)] = [
            ("INBOX", "inbox"), ("Draft", "drafts"), ("Sent", "sent"),
            ("Archive", "archive"), ("Bulk Mail", "junk"), ("Trash", "trash"),
        ]
        for (i, (name, role)) in defs.enumerated() {
            let box = IMAPClient.Mailbox(rawName: name, name: name, delimiter: "/", attributes: [], role: role, isSelectable: true)
            folders[name] = Folder(mailbox: box, uidValidity: UInt32(100 + i))
        }
    }

    func addMessage(folder: String, uid: UInt32, emailId: String?, flags: Set<String>, raw: Data) {
        guard var f = folders[folder] else { return }
        f.highestModSeq += 1
        f.messages[uid] = Stored(uid: uid, emailId: emailId, flags: flags, raw: raw, modSeq: f.highestModSeq)
        f.nextUID = max(f.nextUID, uid + 1)
        folders[folder] = f
    }

    func externalMove(from: String, uid: UInt32, to: String, newUID: UInt32, newFlags: Set<String>) {
        guard var src = folders[from], var msg = src.messages.removeValue(forKey: uid), var dst = folders[to] else { return }
        src.highestModSeq += 1
        folders[from] = src
        dst.highestModSeq += 1
        msg.uid = newUID
        msg.flags = newFlags
        msg.modSeq = dst.highestModSeq
        dst.messages[newUID] = msg
        dst.nextUID = max(dst.nextUID, newUID + 1)
        folders[to] = dst
    }

    func uids(in folder: String) -> [UInt32] {
        Array(folders[folder]?.messages.keys ?? [:].keys).sorted()
    }

    func flags(folder: String, uid: UInt32) -> Set<String> {
        folders[folder]?.messages[uid]?.flags ?? []
    }

    func connect() async throws {}
    func close() async {}

    func listMailboxes() async throws -> [IMAPClient.Mailbox] {
        folders.values.map(\.mailbox)
    }

    func status(_ rawName: String) async throws -> IMAPClient.FolderStatus {
        guard let f = folders[rawName] else { throw IMAPError.refused("no folder") }
        let unseen = f.messages.values.filter { !$0.flags.contains("\\Seen") }.count
        return IMAPClient.FolderStatus(
            messages: f.messages.count, unseen: unseen, uidValidity: f.uidValidity,
            uidNext: f.nextUID, highestModSeq: f.highestModSeq)
    }

    func open(_ rawName: String, readOnly: Bool) async throws -> IMAPClient.OpenedMailbox {
        guard let f = folders[rawName] else { throw IMAPError.refused("no folder") }
        currentFolder = rawName
        return IMAPClient.OpenedMailbox(
            rawName: rawName, exists: f.messages.count, uidValidity: f.uidValidity,
            uidNext: f.nextUID, highestModSeq: f.highestModSeq, readOnly: readOnly)
    }

    func search(_ criteria: String) async throws -> [UInt32] {
        guard let name = currentFolder, let f = folders[name] else { return [] }
        return f.messages.keys.sorted()
    }

    func fetchHeaders(_ uids: [UInt32], headerFields: [String]) async throws -> [IMAPClient.FetchedMessage] {
        guard let name = currentFolder, let f = folders[name] else { return [] }
        return uids.compactMap { uid in
            guard let m = f.messages[uid] else { return nil }
            let headerEnd = m.raw.range(of: Data("\r\n\r\n".utf8))?.lowerBound ?? m.raw.endIndex
            return IMAPClient.FetchedMessage(
                uid: uid, flags: m.flags, internalDate: Date(timeIntervalSince1970: 1_765_792_800),
                size: m.raw.count, emailId: m.emailId, threadId: nil, headerData: Data(m.raw[..<headerEnd]), raw: nil)
        }
    }

    func fetchRaw(_ uids: [UInt32]) async throws -> [IMAPClient.FetchedMessage] {
        guard let name = currentFolder, let f = folders[name] else { return [] }
        return uids.compactMap { uid in
            guard let m = f.messages[uid] else { return nil }
            return IMAPClient.FetchedMessage(
                uid: uid, flags: m.flags, internalDate: Date(timeIntervalSince1970: 1_765_792_800),
                size: m.raw.count, emailId: m.emailId, threadId: nil, headerData: nil, raw: m.raw)
        }
    }

    func fetchFlags(uidSet: String, changedSince: UInt64?) async throws -> [IMAPClient.FetchedMessage] {
        guard let name = currentFolder, let f = folders[name] else { return [] }
        return f.messages.values.filter { changedSince == nil || $0.modSeq > changedSince! }.map {
            IMAPClient.FetchedMessage(uid: $0.uid, flags: $0.flags, emailId: $0.emailId)
        }
    }

    func store(_ uids: [UInt32], flags: [String], add: Bool) async throws {
        guard let name = currentFolder, var f = folders[name] else { return }
        for uid in uids {
            guard var m = f.messages[uid] else { continue }
            f.highestModSeq += 1
            if add { m.flags.formUnion(flags) } else { m.flags.subtract(flags) }
            m.modSeq = f.highestModSeq
            f.messages[uid] = m
        }
        folders[name] = f
    }

    @discardableResult
    func move(_ uids: [UInt32], to destinationRawName: String) async throws -> IMAPClient.CopyResult? {
        guard let name = currentFolder, var src = folders[name], var dst = folders[destinationRawName] else { return nil }
        var map: [UInt32: UInt32] = [:]
        for uid in uids {
            guard var m = src.messages.removeValue(forKey: uid) else { continue }
            let dstUID = dst.nextUID
            dst.nextUID += 1
            dst.highestModSeq += 1
            m.uid = dstUID
            m.modSeq = dst.highestModSeq
            dst.messages[dstUID] = m
            map[uid] = dstUID
        }
        src.highestModSeq += 1
        folders[name] = src
        folders[destinationRawName] = dst
        return IMAPClient.CopyResult(destUidValidity: dst.uidValidity, uidMap: map)
    }

    @discardableResult
    func copy(_ uids: [UInt32], to destinationRawName: String) async throws -> IMAPClient.CopyResult? {
        guard let name = currentFolder, let src = folders[name], var dst = folders[destinationRawName] else { return nil }
        var map: [UInt32: UInt32] = [:]
        for uid in uids {
            guard var m = src.messages[uid] else { continue }
            let dstUID = dst.nextUID
            dst.nextUID += 1
            dst.highestModSeq += 1
            m.uid = dstUID
            m.modSeq = dst.highestModSeq
            dst.messages[dstUID] = m
            map[uid] = dstUID
        }
        folders[destinationRawName] = dst
        return IMAPClient.CopyResult(destUidValidity: dst.uidValidity, uidMap: map)
    }

    func expunge(_ uids: [UInt32]) async throws {
        guard let name = currentFolder, var f = folders[name] else { return }
        for uid in uids { f.messages.removeValue(forKey: uid) }
        f.highestModSeq += 1
        folders[name] = f
    }

    @discardableResult
    func append(_ raw: Data, to rawMailbox: String, flags: [String], date: Date?) async throws -> IMAPClient.AppendResult? {
        guard var f = folders[rawMailbox] else { throw IMAPError.refused("no folder") }
        appendedFolders.append(rawMailbox)
        let uid = f.nextUID
        f.nextUID += 1
        f.highestModSeq += 1
        f.messages[uid] = Stored(uid: uid, emailId: nil, flags: Set(flags), raw: raw, modSeq: f.highestModSeq)
        folders[rawMailbox] = f
        return IMAPClient.AppendResult(uidValidity: f.uidValidity, uid: uid)
    }

    func createMailbox(_ rawName: String) async throws {
        let box = IMAPClient.Mailbox(rawName: rawName, name: IMAPCodec.decodeModifiedUTF7(rawName), delimiter: "/", attributes: [], role: nil, isSelectable: true)
        folders[rawName] = Folder(mailbox: box, uidValidity: 900)
    }

    func renameMailbox(_ oldRawName: String, to newRawName: String) async throws {
        guard var f = folders.removeValue(forKey: oldRawName) else { return }
        f.mailbox.rawName = newRawName
        f.mailbox.name = IMAPCodec.decodeModifiedUTF7(newRawName)
        folders[newRawName] = f
    }

    func deleteMailbox(_ rawName: String) async throws {
        folders.removeValue(forKey: rawName)
    }

    func idle(for durationSeconds: Double, timeout: Double, onChange: @Sendable () -> Void) async throws {}
}

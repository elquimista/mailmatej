import Foundation
import GRDB
import Testing

@testable import MailStore

@Suite struct MailStoreTests {
    let store: MailStore
    let account = AccountRecord(id: "acc", name: "Test", sessionURL: "http://x", username: "me@example.com", authKind: .basic)

    init() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mmj-test-\(UUID().uuidString)")
        store = try MailStore(directory: dir)
        try store.save(account)
        try store.applyMailboxes(accountId: "acc", upserts: [
            IncomingMailbox(remoteId: "in", parentRemoteId: nil, name: "Inbox", role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 1),
            IncomingMailbox(remoteId: "tr", parentRemoteId: nil, name: "Trash", role: "trash", sortOrder: 0, totalEmails: 0, unreadEmails: 0),
            IncomingMailbox(remoteId: "se", parentRemoteId: nil, name: "Sent", role: "sent", sortOrder: 0, totalEmails: 0, unreadEmails: 0),
        ], destroyed: [], replaceAll: true)
    }

    /// Stores messages as a finished download leaves them: listed.
    func upsert(_ messages: [IncomingMessage]) throws {
        try store.upsertMessages(accountId: "acc", messages)
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: messages.map(\.remoteId))
        try store.setDownloadState(1, messageIds: Array(ids.values))
    }

    func message(_ id: String, from: String, to: String = "me@example.com", box: String = "in", at: Double,
                 subject: String = "Hello", keywords: [String] = []) -> IncomingMessage {
        IncomingMessage(
            remoteId: id, threadId: "t\(id)", blobId: "b\(id)", mailboxRemoteIds: [box], keywords: keywords, size: 100,
            receivedAt: Date(timeIntervalSince1970: at), sentAt: nil, messageIdHeader: nil, inReplyTo: nil,
            subject: subject, preview: "preview text \(id)", hasAttachment: false,
            addresses: [.init(role: .from, name: nil, email: from), .init(role: .to, name: nil, email: to)])
    }

    @Test func otherSideIsTheRecipientOfTheirMailAndTheSenderOfMine() throws {
        try upsert([
            message("1", from: "support@vendor.com", to: "alias@gmail.com", at: 100),
            message("2", from: "alias@gmail.com", to: "support@vendor.com", at: 200),
        ])
        let ids = try store.messageIDs(scope: .allMessages)  // newest first
        #expect(try store.otherSide(of: "support@vendor.com", in: ids[1]) == "alias@gmail.com")
        #expect(try store.otherSide(of: "Support@Vendor.com", in: ids[0]) == "alias@gmail.com")
    }

    @Test func toShowsAndSortsByTheRecipients() throws {
        var several = message("1", from: "me@example.com", box: "se", at: 100, subject: "Several")
        several.addresses = [
            .init(role: .from, name: nil, email: "me@example.com"), .init(role: .to, name: "Zoe", email: "zoe@x.com"),
            .init(role: .to, name: nil, email: "ann@x.com"), .init(role: .cc, name: "Cy", email: "cy@x.com"),
        ]
        var none = message("3", from: "me@example.com", box: "se", at: 300, subject: "None")
        none.addresses = [.init(role: .from, name: nil, email: "me@example.com"), .init(role: .bcc, name: nil, email: "b@x.com")]
        try upsert([
            several, message("2", from: "me@example.com", to: "Bob@X.com", box: "se", at: 200, subject: "One"), none,
        ])
        let byTo = try store.messageIDs(scope: .role("sent"), sort: MessageSort(key: .to, ascending: true))
        // No recipient first, then by the first recipient as shown, whatever its case.
        #expect(try byTo.map { try store.rows(ids: [$0]).first?.subject } == ["None", "One", "Several"])
        #expect(try store.rows(ids: byTo).map(\.toDisplay).sorted() == ["", "Zoe, ann@x.com", "bob@x.com"])
    }

    @Test func threadIdConditionFindsTheThreadAsItIsNow() throws {
        func reply(_ id: String, _ header: String, to parent: String?, at: Double) -> IncomingMessage {
            var m = message(id, from: "a@x.com", at: at, subject: "Re: plan")
            m.messageIdHeader = header
            m.inReplyTo = parent
            return m
        }
        try upsert([
            reply("1", "a@x", to: nil, at: 100), reply("2", "b@x", to: "a@x", at: 200), reply("9", "z@x", to: nil, at: 150),
        ])
        let ids = try store.messageIDs(scope: .allMessages)  // newest first: the reply, the other, the first
        let number = try store.threadNumber(of: ids[0])
        #expect(number == (try store.threadNumber(of: ids[2])))
        let condition = SmartCondition.rule(.threadId, .is, String(number))
        #expect(Set(try store.messageIDs(scope: .allMessages, search: condition)) == [ids[0], ids[2]])
        // A new reply joins the saved condition's thread.
        try upsert([reply("3", "c@x", to: "b@x", at: 300)])
        #expect(try store.messageIDs(scope: .allMessages, search: condition).count == 3)
        #expect(try store.messageIDs(scope: .allMessages, search: .rule(.threadId, .isNot, String(number))).count == 1)

        // Saved, the thread outlives its first message: the number moves to the next one.
        let saved = try store.createSmartMailbox(name: "Plan", parentId: nil)
        try store.updateSmartMailbox(id: saved, definition: SmartDefinition(condition: .compound(.all, [condition])))
        try store.deleteMessages(accountId: "acc", remoteIds: ["1"])
        #expect(try store.messageIDs(scope: .smart(saved)).count == 2)
        #expect(try store.smartMailboxes().first { $0.id == saved }?.definition.condition.threadNumbers
            == [try store.threadNumber(of: ids[0])])
    }

    @Test func duplicatingASmartMailboxCopiesItRightAfterIt() throws {
        let first = try store.createSmartMailbox(name: "Credit", parentId: nil)
        let second = try store.createSmartMailbox(name: "Other", parentId: nil)
        var definition = SmartDefinition(sources: SmartSources(scopes: ["role:inbox"]))
        definition.condition = .compound(.all, [.rule(.fromDomain, .is, "payoneer.com")])
        try store.updateSmartMailbox(id: first, definition: definition)
        let copy = try #require(try store.duplicateSmartMailbox(id: first))
        let all = try store.smartMailboxes().filter { $0.parentId == nil }.sorted { $0.sortOrder < $1.sortOrder }
        #expect(all.map(\.id) == [first, copy, second])
        #expect(all[1].name == "Credit copy")
        #expect(all[1].definition == definition)
    }

    @Test func dateConditionsMatchPeriodsAndParts() throws {
        func at(_ text: String) -> Double { try! Date(text, strategy: .iso8601).timeIntervalSince1970 }
        var early = message("1", from: "a@x.com", at: at("2023-12-31T23:30:00Z"))
        early.sentAt = Date(timeIntervalSince1970: at("2023-12-31T23:30:00Z"))
        early.sentZone = 120  // 01:30 on 1 January 2024 for the sender, at +0200
        var late = message("2", from: "b@x.com", at: at("2024-03-15T12:00:00Z"))
        late.sentAt = Date(timeIntervalSince1970: at("2024-03-15T12:00:00Z"))
        late.sentZone = -300
        try upsert([early, late])
        let ids = try store.messageIDs(scope: .allMessages, sort: MessageSort(key: .receivedAt, ascending: true))
        func matching(_ field: SmartField, _ op: SmartOperator, _ value: String = "") throws -> [Int64] {
            let id = try store.createSmartMailbox(name: "\(field.rawValue) \(op)", parentId: nil)
            var definition = SmartDefinition(sources: SmartSources(scopes: ["all"]))
            definition.condition = .compound(.all, [.rule(field, op, value)])
            try store.updateSmartMailbox(id: id, definition: definition)
            return try store.messageIDs(scope: .smart(id), sort: MessageSort(key: .receivedAt, ascending: true))
        }
        // Periods are this Mac's days and months; mid-March is clear of any time zone's edge.
        #expect(try matching(.date, .isExactly, "2024-03") == [ids[1]])
        #expect(try matching(.date, .isExactly, "15.03.2024") == [ids[1]])
        #expect(try matching(.date, .isAfter, "2024-02") == [ids[1]])
        #expect(try matching(.date, .isBefore, "2024-03-15") == [ids[0]])
        #expect(try matching(.date, .exists) == ids)
        #expect(try matching(.dateLocal, .isExactly, "2024-03") == [ids[1]])
        #expect(try matching(.date, .isBefore, "not a date").isEmpty)
        // Parts are in the sender's time zone, as written in its Date header.
        #expect(try matching(.datePart(.year, local: false), .is, "2024") == ids)
        #expect(try matching(.datePart(.day, local: false), .is, "2024-01-01") == [ids[0]])
        #expect(try matching(.datePart(.zone, local: false), .is, "-0500") == [ids[1]])
        #expect(try matching(.datePart(.formatted, local: false), .contains, "07:00:00 -0500") == [ids[1]])
        #expect(try matching(.datePart(.month, local: false), .moreOrEqual, "2024-02") == [ids[1]])
        #expect(try store.fieldValues(.datePart(.year, local: false), sources: SmartSources(scopes: ["all"])) == ["2024"])
        #expect(MailStore.datePeriod("2024-02-30") == nil)
    }

    @Test func dateMeansWhenTheMessageArrived() throws {
        // Written (its Date header) in December, delivered in March: Date is March.
        var delayed = message("1", from: "a@x.com", at: try Date("2024-03-20T12:00:00Z", strategy: .iso8601).timeIntervalSince1970)
        delayed.sentAt = try Date("2023-12-20T12:00:00Z", strategy: .iso8601)
        try upsert([delayed])
        let id = try store.createSmartMailbox(name: "March", parentId: nil)
        var definition = SmartDefinition(sources: SmartSources(scopes: ["all"]))
        definition.condition = .compound(.all, [.rule(.date, .isExactly, "2024-03"), .rule(.datePart(.year, local: true), .is, "2024")])
        try store.updateSmartMailbox(id: id, definition: definition)
        #expect(try store.messageIDs(scope: .smart(id)).count == 1)
    }

    @Test func messagesAnsweringTheSameMissingMessageThreadByArrival() {
        // A Zendesk ticket: each message "replies" to the ticket's id, which no message has.
        let rows = [
            MailStore.ThreadInput(id: 3, account: "a", at: 300, seen: false, messageId: "c@z", inReplyTo: "ticket@z"),
            MailStore.ThreadInput(id: 1, account: "a", at: 100, seen: false, messageId: "a@z", inReplyTo: "ticket@z"),
            MailStore.ThreadInput(id: 2, account: "a", at: 200, seen: false, messageId: "b@z", inReplyTo: "ticket@z"),
            MailStore.ThreadInput(id: 4, account: "a", at: 400, seen: false, messageId: "d@z", inReplyTo: "other@z"),
        ]
        let parent = MailStore.Threads(rows).parent
        let parents = Dictionary(uniqueKeysWithValues: rows.indices.compactMap { i in
            parent[i] >= 0 ? (rows[i].id, rows[Int(parent[i])].id) : nil
        })
        #expect(parents == [2: 1, 3: 2])
        let threaded = MailStore.thread(rows, expanded: [MailStore.threadKeys(rows)[1]!], opened: [2])
        #expect(threaded.first { $0.id == 1 }?.size == 3)
        #expect(threaded.map { "\($0.id):\($0.depth)" }.contains("3:2"))
    }

    @Test func quotedTextSplitsPlainAndHTML() {
        let plain = QuotedText.split(plain: "Sounds good.\n\nOn 1 Oct, Ann wrote:\n> invoice attached\n>> older")
        #expect(plain.unquoted == "Sounds good.\n\nOn 1 Oct, Ann wrote:")
        #expect(plain.quoted == "invoice attached\nolder")
        let html = QuotedText.split(
            html: "<p>Sounds good.</p><blockquote><p>invoice attached</p><blockquote>older</blockquote> tail</blockquote><p>Bye</p>")
        #expect(html.unquoted == "Sounds good.\nBye")
        #expect(html.quoted.contains("invoice attached") && html.quoted.contains("older") && html.quoted.contains("tail"))
        #expect(!html.unquoted.contains("invoice"))
    }

    @Test func unquotedAndQuotedTextConditionsSearchTheirParts() throws {
        try upsert([
            message("1", from: "a@x.com", at: 100, subject: "Re: plan"), message("2", from: "b@x.com", at: 200, subject: "Invoice"),
        ])
        let ids = try store.messageIDs(scope: .allMessages, sort: MessageSort(key: .receivedAt, ascending: true))
        try store.saveBody(messageId: ids[0], MessageBody(html: nil, text: "Sounds good.\n> the invoice is attached"))
        try store.saveBody(messageId: ids[1], MessageBody(html: "<p>Here is the invoice.</p>", text: nil))
        // Indexed text survives the message being updated again (a flag change).
        try upsert([message("1", from: "a@x.com", at: 100, subject: "Re: plan", keywords: ["$seen"])])
        func matching(_ field: SmartField) throws -> [Int64] {
            let id = try store.createSmartMailbox(name: field.rawValue, parentId: nil)
            var definition = SmartDefinition(sources: SmartSources(scopes: ["all"]))
            definition.condition = .compound(.all, [.rule(field, .contains, "invoice")])
            try store.updateSmartMailbox(id: id, definition: definition)
            return try store.messageIDs(scope: .smart(id), sort: MessageSort(key: .receivedAt, ascending: true))
        }
        #expect(try matching(.unquoted) == [ids[1]])  // only the second wrote it (HTML-only, indexed too)
        #expect(try matching(.quoted) == [ids[0]])  // the first only quotes it
        #expect(try matching(.body) == ids)  // Message Text: both, as before
        #expect(try matching(.headersOrUnquoted) == [ids[1]])
    }

    @Test func aSmartMailboxOfSubmailboxesListsFromItsCounterAndSearchesThemAll() throws {
        try upsert([
            message("1", from: "a@bank.com", at: 100, subject: "Invoice paid"), message("2", from: "b@bank.com", at: 200, subject: "Hello"),
            message("3", from: "c@shop.com", at: 300, subject: "Invoice due"), message("4", from: "d@other.com", at: 400, subject: "Invoice"),
        ])
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2", "3", "4"])
        // A container (no mailboxes or conditions of its own) of two smart mailboxes, as Credit and Debit are.
        let money = try store.createSmartMailbox(name: "Money", parentId: nil)
        try store.updateSmartMailbox(id: money, definition: SmartDefinition(sources: SmartSources(scopes: [], includeSubmailboxes: true)))
        for domain in ["bank.com", "shop.com"] {
            let child = try store.createSmartMailbox(name: domain, parentId: money)
            try store.updateSmartMailbox(id: child, definition: SmartDefinition(condition: .compound(.all, [.rule(.fromDomain, .is, domain)])))
        }
        func listed(search: SmartCondition? = nil) throws -> Set<Int64> {
            let flat = try store.messageIDs(scope: .smart(money), search: search)
            #expect(Set(try store.threadedMessages(scope: .smart(money), search: search).threadOf.keys) == Set(flat))
            return Set(flat)
        }
        // A search narrows every submailbox's messages, not just the last's.
        #expect(try listed() == [ids["1"]!, ids["2"]!, ids["3"]!])
        #expect(try listed(search: .quickSearch("invoice")) == [ids["1"]!, ids["3"]!])
        // From the counter, as the sidebar keeps it, the same, and following changes made since.
        let counter = try SmartCounter(store: store)
        try counter.refresh()
        #expect(try listed(search: .quickSearch("invoice")) == [ids["1"]!, ids["3"]!])
        try store.upsertMessages(accountId: "acc", [message("5", from: "e@shop.com", at: 500, subject: "Invoice again")])
        let five = try #require(try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["5"])["5"])
        try store.setDownloadState(1, messageIds: [five])
        #expect(try listed() == [ids["1"]!, ids["2"]!, ids["3"]!, five])
        try store.deleteMessages(accountId: "acc", remoteIds: ["1"])
        #expect(try listed(search: .quickSearch("invoice")) == [ids["3"]!, five])
    }

    @Test func aQuietSpellDoesntKeepSmartMailboxesFromTheCounter() throws {
        try upsert([message("1", from: "a@bank.com", at: 100), message("2", from: "b@shop.com", at: 200)])
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2"])
        let bank = try store.createSmartMailbox(name: "Bank", parentId: nil)
        try store.updateSmartMailbox(id: bank, definition: SmartDefinition(condition: .compound(.all, [.rule(.fromDomain, .is, "bank.com")])))
        // Its count anew always due, as after ten quiet minutes: listing still takes the changes in.
        let counter = try SmartCounter(store: store, recountingEvery: .zero)
        try counter.refresh()
        #expect(counter.members(listing: bank) == [ids["1"]!])
        try store.upsertMessages(accountId: "acc", [message("3", from: "c@bank.com", at: 300)])
        let three = try #require(try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["3"])["3"])
        try store.setDownloadState(1, messageIds: [three])
        #expect(counter.members(listing: bank) == [ids["1"]!, three])
        // A smart mailbox changed since: counted anew at the next refresh, listed by its conditions meanwhile.
        try store.updateSmartMailbox(id: bank, definition: SmartDefinition(condition: .compound(.all, [.rule(.fromDomain, .is, "shop.com")])))
        #expect(counter.members(listing: bank) == nil)
        #expect(try store.messageIDs(scope: .smart(bank)) == [ids["2"]!])
        try counter.refresh()
        #expect(counter.members(listing: bank) == [ids["2"]!])
    }

    @Test func specialMailboxesPlacedInASmartMailboxCountAsItsSubmailboxes() throws {
        try upsert([
            message("1", from: "a@x.com", at: 100), message("2", from: "me@example.com", box: "se", at: 200),
        ])
        // A smart mailbox with no mailboxes of its own, including its submailboxes.
        let id = try store.createSmartMailbox(name: "Mine", parentId: nil)
        try store.updateSmartMailbox(id: id, definition: SmartDefinition(sources: SmartSources(scopes: [], includeSubmailboxes: true)))
        #expect(try store.messageIDs(scope: .smart(id)).isEmpty)
        try store.placeSpecialMailbox(key: "role:sent", inside: id, index: 0)
        #expect(try store.specialPlacements().map(\.key) == ["role:sent"])
        #expect(try store.messageIDs(scope: .smart(id)).count == 1)  // Sent's message
        try store.placeSpecialMailbox(key: "role:inbox", inside: id, index: 0)
        #expect(try store.specialPlacements().map(\.key) == ["role:inbox", "role:sent"])  // in the order placed
        #expect(try store.messageIDs(scope: .smart(id)).count == 2)
        // Back at the top, and gone with the smart mailbox.
        try store.placeSpecialMailbox(key: "role:inbox", inside: nil, index: 0)
        #expect(try store.messageIDs(scope: .smart(id)).count == 1)
        try store.deleteSmartMailbox(id: id)
        #expect(try store.specialPlacements().isEmpty)
    }

    @Test func smartMailboxesMatchTheirConditions() throws {
        try upsert([
            message("1", from: "pay@payoneer.com", at: 100, subject: "You Have Received a Payment!"),
            message("2", from: "news@payoneer.com", at: 200, subject: "Newsletter"),
            message("3", from: "x@other.com", at: 300, subject: "Payment from Bob was deposited", keywords: ["$seen"]),
            message("4", from: "pay@payoneer.com", box: "tr", at: 400, subject: "You Have Received a Payment!"),
            message("5", from: "pay@payoneer.com", at: 500, subject: "Payment from Ann was deposited"),
        ])
        func subjects(_ scope: MessageScope) throws -> Set<String> {
            Set(try store.rows(ids: try store.messageIDs(scope: scope)).map { $0.subject })
        }
        // MailMate's Credit: Payoneer: From › Domain is payoneer.com, and Any of a subject or All of two words.
        let id = try store.createSmartMailbox(name: "Credit: Payoneer", parentId: nil)
        var definition = SmartDefinition()
        definition.condition = .compound(.all, [
            .rule(.fromDomain, .is, "Payoneer.com"),
            .compound(.any, [
                .rule(.subject, .is, "You have received a payment!"),
                .compound(.all, [.rule(.subject, .contains, "payment from"), .rule(.subject, .contains, "deposited")]),
            ]),
        ])
        try store.updateSmartMailbox(id: id, definition: definition)
        #expect(try subjects(.smart(id)) == ["Payment from Ann was deposited", "You Have Received a Payment!"])  // trash excluded

        // An unchecked row doesn't count.
        definition.condition = .compound(.all, [.rule(.fromDomain, .is, "payoneer.com"), .rule(.subject, .is, "Newsletter", enabled: false)])
        try store.updateSmartMailbox(id: id, definition: definition)
        #expect(try store.messageIDs(scope: .smart(id)).count == 3)

        // None of the rows: payoneer.com mail that is neither newsletter nor deposit.
        definition.condition = .compound(.all, [
            .rule(.fromDomain, .is, "payoneer.com"),
            .compound(.none, [.rule(.subject, .is, "Newsletter"), .rule(.subject, .contains, "deposited")]),
        ])
        try store.updateSmartMailbox(id: id, definition: definition)
        #expect(try subjects(.smart(id)) == ["You Have Received a Payment!"])
        definition.condition = .compound(.all, [.rule(.fromDomain, .is, "payoneer.com")])
        try store.updateSmartMailbox(id: id, definition: definition)

        // Negation, status and a child that starts from its parent's messages.
        let child = try store.createSmartMailbox(name: "Unread elsewhere", parentId: nil)
        try store.updateSmartMailbox(id: child, definition: SmartDefinition(
            sources: SmartSources(scopes: ["role:inbox"]),
            condition: .compound(.all, [.rule(.fromDomain, .isNot, "payoneer.com")])))
        #expect(try subjects(.smart(child)) == ["Payment from Bob was deposited"])
        let nested = try store.createSmartMailbox(name: "Nested", parentId: id)
        #expect(try store.smartMailboxes().first { $0.id == nested }?.definition.sources.scopes == ["smart:\(id)"])
        // Sources nest too: Inbox, or All of (All Messages and not Inbox) - the latter matching Sent only.
        let sourced = try store.createSmartMailbox(name: "Sourced", parentId: nil)
        try store.updateSmartMailbox(id: sourced, definition: SmartDefinition(sources: SmartSources(root: .compound(.any, [
            .rule(.mailbox, .is, "role:sent"),
            .compound(.all, [.rule(.mailbox, .is, "all"), .rule(.mailbox, .isNot, "role:inbox")]),
        ]))))
        #expect(try store.messageIDs(scope: .smart(sourced)).isEmpty)
        try store.deleteSmartMailbox(id: sourced)
        try store.updateSmartMailbox(id: nested, definition: SmartDefinition(
            sources: SmartSources(scopes: ["smart:\(id)"]), condition: .compound(.all, [.rule(.status, .is, "unread")])))
        #expect(try store.messageIDs(scope: .smart(nested)).count == 3)

        // Submailboxes by From › Address.
        let values = try store.smartValues(id: id, field: .fromAddress)
        #expect(values.map(\.value) == ["news@payoneer.com", "pay@payoneer.com"])  // A to Z
        #expect(values.map(\.unread) == [1, 2])
        #expect(try store.messageIDs(scope: .smartValue(id, .fromAddress, "news@payoneer.com")).count == 1)
        #expect(MessageScope(key: MessageScope.smartValue(id, .fromName, "A: B").key) == .smartValue(id, .fromName, "A: B"))

        // "Include messages in any submailboxes": an empty-handed parent shows its children's messages.
        let parent = try store.createSmartMailbox(name: "Parent", parentId: nil)
        try store.updateSmartMailbox(id: parent, definition: SmartDefinition(
            condition: .compound(.all, [.rule(.subject, .is, "nothing matches this")])))
        let kid = try store.createSmartMailbox(name: "Kid", parentId: parent)
        try store.updateSmartMailbox(id: kid, definition: SmartDefinition(condition: .compound(.all, [.rule(.subject, .is, "Newsletter")])))
        #expect(try store.messageIDs(scope: .smart(parent)).isEmpty)
        var including = try #require(try store.smartMailboxes().first { $0.id == parent }).definition
        including.sources.includeSubmailboxes = true
        try store.updateSmartMailbox(id: parent, definition: including)
        #expect(try subjects(.smart(parent)) == ["Newsletter"])
        try store.deleteSmartMailbox(id: parent)

        // Mailboxes that use each other as sources match nothing rather than loop.
        try store.updateSmartMailbox(id: id, definition: SmartDefinition(sources: SmartSources(scopes: ["smart:\(nested)"])))
        #expect(try store.messageIDs(scope: .smart(id)).isEmpty)
        try store.deleteSmartMailbox(id: id)
        #expect(try store.smartMailboxes().map(\.id) == [child])  // the nested one went with it
    }

    @Test func smartFieldsCoverMailMatesMenu() throws {
        var a = message("a", from: "Ann <ann@mail.payoneer.co.uk>", at: 100, subject: "One", keywords: ["$label1"])
        a.addresses = [.init(role: .from, name: "Ann Lee", email: "ann@mail.payoneer.co.uk"), .init(role: .bcc, name: nil, email: "me@example.com")]
        let b = message("b", from: "bob@x.com", at: Date().timeIntervalSince1970 - 3600, subject: "Two")
        try upsert([a, b])
        let id = try store.createSmartMailbox(name: "S", parentId: nil)
        func matches(_ condition: SmartCondition) throws -> Set<String> {
            try store.updateSmartMailbox(id: id, definition: SmartDefinition(condition: .compound(.all, [condition])))
            return Set(try store.rows(ids: try store.messageIDs(scope: .smart(id))).map(\.subject))
        }
        #expect(try matches(.rule(.address(.from, .user), .is, "ann")) == ["One"])
        #expect(try matches(.rule(.address(.from, .top), .is, "uk")) == ["One"])
        #expect(try matches(.rule(.address(.from, .second), .is, "co.uk")) == ["One"])
        #expect(try matches(.rule(.address(.from, .third), .is, "payoneer.co.uk")) == ["One"])
        #expect(try matches(.rule(.address(.from, .all), .contains, "ann lee")) == ["One"])  // No Specifier: name or address
        #expect(try matches(.rule(.address(.from, .all), .is, "Ann Lee <ann@mail.payoneer.co.uk>")) == ["One"])  // or both
        #expect(try store.fieldValues(.address(.from, .all), sources: SmartSources(scopes: [])) == ["Ann Lee <ann@mail.payoneer.co.uk>", "bob@x.com"])
        #expect(try matches(.rule(.address(.recipient, .address), .is, "me@example.com")) == ["One", "Two"])  // Bcc, To
        #expect(try matches(.rule(.address(.bcc, .address), .is, "me@example.com")) == ["One"])
        #expect(try matches(.rule(.keyword, .is, "$label1")) == ["One"])
        #expect(try matches(.rule(.sent, .withinLast, "1")) == ["Two"])
        #expect(try matches(.rule(.status, .isNot, "unread")) == [])
        // Submailboxes by any text field: keyword, From ‣ Second-Level, From (whole address).
        try store.updateSmartMailbox(id: id, definition: SmartDefinition())
        #expect(try store.smartValues(id: id, field: .keyword).map(\.value) == ["$label1"])
        #expect(Set(try store.smartValues(id: id, field: .address(.from, .second)).map(\.value)) == ["co.uk", "x.com"])
        #expect(try store.messageIDs(scope: .smartValue(id, .address(.from, .all), "Ann Lee <ann@mail.payoneer.co.uk>")).count == 1)
        #expect(!MailStore.canSplit(by: .received) && MailStore.canSplit(by: .filename))
        #expect(try store.smartValues(id: id, field: .mailbox).map(\.value) == ["Inbox \u{2013} Test"])
        #expect(try store.messageIDs(scope: .smartValue(id, .mailbox, "Inbox \u{2013} Test")).count == 2)
        #expect(try store.smartValues(id: id, field: .account).map(\.value) == ["Test"])
        // By name, senders without one go into "Other" (""), last.
        #expect(try store.smartValues(id: id, field: .fromName).map(\.value) == ["Ann Lee", ""])
        #expect(try store.rows(ids: try store.messageIDs(scope: .smartValue(id, .fromName, ""))).map(\.subject) == ["Two"])
        // Values within an account (both "each account" and a value split).
        #expect(try store.smartValues(id: id, field: .keyword, account: "acc").map(\.value) == ["$label1"])
        #expect(try store.smartValues(id: id, field: .keyword, account: "other").isEmpty)
        let grouped = MessageScope.smartAccountValue(id, "acc", .keyword, "$label1")
        #expect(MessageScope(key: grouped.key) == grouped)
        #expect(try store.messageIDs(scope: grouped).count == 1)
        // A special mailbox's submailboxes by value: Inbox by From ‣ Name, and within an account.
        #expect(try store.values(of: .fromName, in: .role("inbox")).map(\.value) == ["Ann Lee", ""])
        let byName = MessageScope.value(.role("inbox"), .fromName, "Ann Lee")
        #expect(try store.rows(ids: try store.messageIDs(scope: byName)).map(\.subject) == ["One"])
        #expect(MessageScope(key: MessageScope.value(.role("inbox"), .fromName, "A|B: C").key) == .value(.role("inbox"), .fromName, "A|B: C"))
        #expect(try store.values(of: .keyword, in: .allInAccount("acc")).map(\.value) == ["$label1"])
        #expect(try store.values(of: .keyword, in: .allInAccount("other")).isEmpty)
        // Date's parts that group mail split too, and Content-Type; Time and Formatted don't.
        #expect(MailStore.canSplit(by: .datePart(.year, local: true)) && MailStore.canSplit(by: .contentTypeType))
        #expect(!MailStore.canSplit(by: .datePart(.time, local: false)) && !MailStore.canSplit(by: .date))
        let years = try store.values(of: .datePart(.year, local: true), in: .allMessages)
        #expect(years.count == 2)
        #expect(try store.messageIDs(scope: .value(.allMessages, .datePart(.year, local: true), years[1].value)).count == 1)
        // MailMate's operators and Options.
        #expect(try matches(.rule(.subject, .isIn, "two, three")) == ["Two"])
        #expect(try matches(.rule(.subject, .isNotIn, "two")) == ["One"])
        #expect(try matches(.rule(.subject, .lessOrEqual, "one")) == ["One"])
        #expect(try matches(.rule(.subject, .moreOrEqual, "p")) == ["Two"])
        #expect(try matches(.rule(.address(.bcc, .address), .exists, "")) == ["One"])
        #expect(try matches(.rule(.address(.bcc, .address), .notExists, "")) == ["Two"])
        #expect(try matches(.rule(.subject, .contains, "ONE")) == ["One"])
        #expect(try matches(.rule(.subject, .contains, "ONE", options: .caseSensitive)) == [])
        #expect(try matches(.rule(.subject, .is, "One", options: .caseSensitive)) == ["One"])
    }

    @Test func rulesMatchNewMessagesInTheirMailbox() throws {
        try upsert([
            message("1", from: "alert@alert.go2bank.com", at: 100, subject: "Your GO2bank statement"),
            message("2", from: "alert@alert.go2bank.com", box: "se", at: 200, subject: "Your GO2bank statement"),
            message("3", from: "x@other.com", at: 300, subject: "Your GO2bank statement"),
        ])
        let ids = try store.messageIDs(accountId: "acc", remoteIds: ["1", "2", "3"])
        #expect(ids.count == 3)
        let rule = RuleDefinition(name: "GO2bank alerts", condition: .compound(.all, [
            .rule(.fromDomain, .is, "alert.go2bank.com"), .rule(.subject, .contains, "go2bank stat"),
        ]), actions: [RuleAction(kind: .setKeyword, value: "$seen"), RuleAction(kind: .delete)])
        let id = try store.createRule(mailboxKey: "role:inbox", definition: rule)
        let record = try #require(try store.rules(mailboxKey: "role:inbox").first)
        #expect(record.id == id && record.definition == rule)
        // Only the inbox message from that domain: not the one in Sent, not another sender.
        #expect(try store.rows(ids: try store.messages(ids, matching: record)).map(\.subject) == ["Your GO2bank statement"])
        #expect(try store.messages(ids, matching: record).count == 1)
        // Applied to another list (Apply Rules to Current List): wherever they are, the one in Sent too.
        #expect(try store.messages(ids, matching: record, anywhere: true).count == 2)
        // Subrules: duplicated with their rule, deleted with it.
        let sub = try store.createRule(mailboxKey: "role:inbox", parentId: id, definition: RuleDefinition(name: "Sub"))
        #expect(try store.rules().first { $0.id == sub }?.parentId == id)
        let copy = try #require(try store.duplicateRule(id: id))
        let all = try store.rules(mailboxKey: "role:inbox")
        #expect(all.first { $0.id == copy }?.definition.name == "GO2bank alerts copy")
        #expect(all.contains { $0.parentId == copy && $0.definition.name == "Sub" })
        #expect(all.filter { $0.parentId == nil }.map(\.id) == [id, copy])  // the copy right after it
        try store.deleteRule(id: id)
        try store.deleteRule(id: copy)
        #expect(try store.rules().isEmpty)
    }

    /// Apply Rules ▸ All Messages hands a rule a whole mailbox: more messages than one query can name.
    @Test func rulesMatchAWholeMailbox() throws {
        try upsert((1...1200).map { message("\($0)", from: $0.isMultiple(of: 3) ? "a@speedify.com" : "b@other.com", at: Double($0)) })
        let ids = try store.messageIDs(scope: .role("inbox"))
        #expect(ids.count == 1200)
        let rule = RuleDefinition(name: "False positives", condition: .rule(.fromDomain, .is, "speedify.com"))
        _ = try store.createRule(mailboxKey: "role:inbox", definition: rule)
        let record = try #require(try store.rules(mailboxKey: "role:inbox").first)
        #expect(try store.messages(ids, matching: record).count == 400)
    }

    @Test func specialMailboxConditionsNarrowThemAndTheirSubmailboxes() throws {
        try upsert([
            message("1", from: "news@shop.com", at: 100, subject: "Sale"),
            message("2", from: "ann@x.com", at: 200, subject: "Lunch"),
        ])
        let inbox = try #require(try store.mailbox(accountId: "acc", role: "inbox"))
        #expect(try store.messageIDs(scope: .role("inbox")).count == 2)
        try store.setSpecialCondition(.compound(.none, [.rule(.fromDomain, .is, "shop.com")]), key: "role:inbox")
        #expect(store.hasSpecialCondition(key: "role:inbox"))
        #expect(try store.rows(ids: try store.messageIDs(scope: .role("inbox"))).map(\.subject) == ["Lunch"])
        // Its submailbox (the account's Inbox) is narrowed too; the account's folder itself isn't.
        let child = MessageScope.within("role:inbox", .mailbox(inbox.id))
        #expect(MessageScope(key: child.key) == child)
        #expect(try store.messageIDs(scope: child).count == 1)
        #expect(try store.messageIDs(scope: .mailbox(inbox.id)).count == 2)
        // A condition naming its own mailbox doesn't loop.
        try store.setSpecialCondition(.compound(.all, [.rule(.mailbox, .is, "role:inbox")]), key: "role:inbox")
        #expect(try store.messageIDs(scope: .role("inbox")).count == 2)
        try store.setSpecialCondition(.compound(.all, []), key: "role:inbox")
        #expect(!store.hasSpecialCondition(key: "role:inbox"))
    }

    @Test func noMailboxesMeansNoMessages() throws {
        try upsert([message("1", from: "a@x.com", at: 100)])
        let id = try store.createSmartMailbox(name: "New", parentId: nil)  // MailMate's new one: no mailboxes
        #expect(try store.messageIDs(scope: .smart(id)).isEmpty)
        try store.updateSmartMailbox(id: id, definition: SmartDefinition(sources: SmartSources(scopes: ["all"])))
        #expect(try store.messageIDs(scope: .smart(id)).count == 1)
    }

    @Test func messagesWithoutBodyAreThoseNotYetFetched() throws {
        try store.upsertMessages(accountId: "acc", [message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", at: 200)])
        let ids = try store.messageIDs(accountId: "acc", remoteIds: ["1"])
        try store.saveBody(messageId: ids[0], MessageBody(html: nil, text: "Fetched"))
        #expect(try store.messagesWithoutBody(accountId: "acc", remoteIds: ["1", "2", "3"]).map(\.remoteId) == ["2"])
        #expect(try store.messagesWithoutBody(accountId: "other", remoteIds: ["2"]).isEmpty)
    }

    @Test func smartMailboxesInsideSpecialOnes() throws {
        try upsert([message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", box: "tr", at: 200)])
        let id = try store.createSmartMailbox(name: "In All", parentId: nil, parentKey: "all")
        let record = try #require(try store.smartMailboxes().first { $0.id == id })
        #expect(record.parentKey == "all" && record.definition.sources.scopes == ["all"])  // starts from All Messages
        #expect(try store.messageIDs(scope: .smart(id)).count == 1)  // not the one in Deleted Messages
        try store.moveSmartMailbox(id: id, toParent: nil, parentKey: "role:inbox", index: 0)
        #expect(try store.smartMailboxes().first { $0.id == id }?.parentKey == "role:inbox")
        try store.moveSmartMailbox(id: id, toParent: nil, index: 0)  // back to the top level
        #expect(try store.smartMailboxes().first { $0.id == id }?.parentKey == nil)
    }

    @Test func smartMailboxesMoveAndNest() throws {
        let a = try store.createSmartMailbox(name: "A", parentId: nil)
        let b = try store.createSmartMailbox(name: "B", parentId: nil)
        let c = try store.createSmartMailbox(name: "C", parentId: nil)
        try store.moveSmartMailbox(id: c, toParent: nil, index: 0)
        #expect(try store.smartMailboxes().filter { $0.parentId == nil }.map(\.name) == ["C", "A", "B"])
        try store.moveSmartMailbox(id: a, toParent: b, index: 0)  // into B
        #expect(try store.smartMailboxes().first { $0.id == a }?.parentId == b)
        try store.moveSmartMailbox(id: b, toParent: a, index: 0)  // not into its own child
        #expect(try store.smartMailboxes().first { $0.id == b }?.parentId == nil)
    }

    @Test func scopesAndOrdering() throws {
        try upsert([
            message("1", from: "a@x.com", at: 100),
            message("2", from: "b@x.com", box: "tr", at: 200),
            message("3", from: "c@x.com", at: 300, keywords: ["$flagged", "$seen"]),
        ])
        let inbox = try store.messageIDs(scope: .role("inbox"))
        #expect(inbox.count == 2)
        #expect(try store.rows(ids: [inbox[0]]).first?.fromEmail == "c@x.com")  // newest first
        #expect(try store.messageIDs(scope: .allMessages).count == 2)  // trash excluded
        #expect(try store.messageIDs(scope: .everything).count == 3)  // All / Junk / Deleted: trash too
        #expect(MessageScope(key: MessageScope.everything.key) == .everything)
        #expect(try store.messageIDs(scope: .flagged).count == 1)
        let bySubject = try store.messageIDs(scope: .role("inbox"), sort: MessageSort(key: .from, ascending: true))
        #expect(try store.newestMessageID(scope: .role("inbox")) == bySubject.last)  // c@x.com, newest
        #expect(try store.rows(ids: inbox).first { $0.fromEmail == "c@x.com" }?.isSeen == true)
    }

    @Test func upsertUpdatesInPlaceAndDeleteCascades() throws {
        try upsert([message("1", from: "a@x.com", at: 100)])
        let id = try #require(store.messageIDs(scope: .allMessages).first)
        try upsert([message("1", from: "a@x.com", box: "tr", at: 100, keywords: ["$seen"])])
        #expect(try store.messageIDs(scope: .allMessages).isEmpty)
        #expect(try store.messageIDs(scope: .role("trash")) == [id])  // same local id

        try store.deleteMessages(accountId: "acc", remoteIds: ["1"])
        #expect(try store.messageIDs(scope: .account("acc")).isEmpty)
        #expect(try store.correspondenceIDs(email: "a@x.com").isEmpty)
        #expect(try store.messageIDs(scope: .account("acc"), search: .quickSearch("preview")).isEmpty)
    }

    @Test func correspondence() throws {
        try upsert([
            message("1", from: "Ada@X.com", at: 100),
            message("2", from: "me@example.com", to: "ada@x.com", box: "se", at: 200),
            message("3", from: "bob@x.com", at: 300),
        ])
        let me = try store.myAddresses()
        #expect(me.contains("me@example.com"))
        let sent = try #require(try store.messageIDs(scope: .role("sent")).first)
        #expect(try store.correspondent(messageId: sent, myAddresses: me) == "ada@x.com")
        let thread = try store.correspondenceIDs(email: "ada@x.com")
        #expect(thread.count == 2)
        #expect(thread.first == sent)
        let oldestFirst = try store.correspondenceIDs(email: "ada@x.com", sort: MessageSort(key: .receivedAt, ascending: true))
        #expect(oldestFirst == thread.reversed())

        // Deleted messages are left out, unless the pane is for that message.
        try upsert([message("4", from: "ada@x.com", box: "tr", at: 400)])
        let deleted = try #require(try store.messageIDs(scope: .role("trash")).first)
        #expect(try store.correspondenceIDs(email: "ada@x.com") == thread)
        #expect(try store.correspondenceIDs(email: "ada@x.com", keeping: deleted) == [deleted] + thread)
    }

    @Test func addressFieldParsing() {
        #expect(AccountRecord.addresses(in: "a@x.com, <B@Y.org>; Name <c@z.co.uk>, a@x.com d@w.io junk") == ["a@x.com", "b@y.org", "c@z.co.uk", "d@w.io"])
        let named = AccountRecord.namedAddresses(in: #""Sales, EU" <s@x.com>, eScreenly Support <support@x.com>, <p@x.com>"#)
        #expect(named.map(\.email) == ["s@x.com", "support@x.com", "p@x.com"])
        #expect(named.map(\.name) == ["Sales, EU", "eScreenly Support", nil])
        #expect(AccountRecord.addresses(in: "").isEmpty)
    }

    @Test func identitiesFollowTheAddressField() throws {
        try store.replaceIdentities(accountId: "acc", [("1", "", "abuse@x.com"), ("2", "", "me@example.com"), ("3", "", "pm@x.com")])
        #expect(try store.identities().map(\.email) == ["abuse@x.com", "me@example.com", "pm@x.com"])  // none listed: all
        var listed = account
        listed.emailAddresses = "pm@x.com, <me@example.com>, eScreenly Support <support@other.com>"
        listed.fullName = "Postmaster"
        try store.save(listed)
        let ids = try store.identities()
        #expect(ids.map(\.email) == ["pm@x.com", "me@example.com", "support@other.com"])  // listed, in order
        #expect(ids[0].name == "Postmaster" && ids[0].remoteId == "3" && ids[0].envelopeEmail == nil)
        // No server identity: sent through the login's own one (its username), with the field's name.
        #expect(ids[2].name == "eScreenly Support" && ids[2].remoteId == "2" && ids[2].envelopeEmail == "me@example.com")
        #expect(try store.myAddresses().contains("support@other.com"))
    }

    @Test func signaturesAreThisMacsThenTheServers() throws {
        try store.saveSignature(SignatureRecord(id: "b", name: "Short", text: "B"))
        try store.saveSignature(SignatureRecord(id: "a", name: "Work", text: "A", html: "<b>A</b>", addresses: "*@x.com"))
        try store.saveSignature(SignatureRecord(id: "b", name: "Shorter", text: "B2"))  // changed in place
        try store.replaceIdentities(
            accountId: "acc", [("1", "", "me@example.com"), ("2", "", "pm@x.com")],
            signatures: ["2": ("PM", "")])
        let all = try store.signatures()
        #expect(all.map(\.name) == ["Shorter", "Work", "pm@x.com"])
        #expect(all[1].html == "<b>A</b>" && all[2].html == nil)
        #expect(all[2].server == SignatureRecord.Server(accountId: "acc", identityId: "2", email: "pm@x.com"))
        // A JMAP identity can keep one; an address of none can't.
        #expect(try store.jmapIdentity(email: "ME@example.com")?.identityId == "1")
        #expect(try store.jmapIdentity(email: "other@example.com") == nil)
        try store.setIdentitySignature(accountId: "acc", identityId: "2", text: "", html: "")
        try store.deleteSignature(id: "b")
        #expect(try store.signatures().map(\.id) == ["a"])
    }

    /// A sync's signatures show in Settings at once; the checks finding them unchanged write nothing.
    @Test func changedIdentitiesShowAndUnchangedOnesWriteNothing() throws {
        let count = Counter()
        let observation = store.observeChanges { count.increment() }
        defer { observation.cancel() }
        let identities: [(remoteId: String, name: String, email: String)] = [("2", "PM", "pm@x.com"), ("1", "", "Me@x.com")]
        try store.replaceIdentities(accountId: "acc", identities, signatures: ["2": ("PM", "<p>PM</p>")])
        #expect(count.value == 1)
        try store.replaceIdentities(accountId: "acc", identities.reversed(), signatures: ["2": ("PM", "<p>PM</p>")])
        #expect(count.value == 1)
        try store.replaceIdentities(accountId: "acc", identities, signatures: ["2": ("PM, Inc.", "<p>PM, Inc.</p>")])
        #expect(count.value == 2)
        #expect(try store.signatures().map(\.text) == ["PM, Inc."])
        try store.replaceIdentities(accountId: "acc", Array(identities.prefix(1)), signatures: ["2": ("PM, Inc.", "<p>PM, Inc.</p>")])
        #expect(count.value == 3)
        #expect(try store.jmapIdentity(email: "me@x.com") == nil)
    }

    @Test func signaturesAreForTheirAddresses() {
        func sig(_ addresses: String) -> SignatureRecord { SignatureRecord(id: "x", name: "x", text: "", addresses: addresses) }
        #expect(sig("").isFor("anyone@x.com"))
        #expect(sig("mm-*@freron.com").isFor("MM-sales@freron.com"))
        #expect(!sig("mm-*@freron.com").isFor("sales@freron.com"))
        #expect(sig("{personal@example.com,work@example.com}").isFor("work@example.com"))
        #expect(sig("personal@example.com, *@work.org").isFor("me@work.org"))
        #expect(!sig("{personal@example.com,work@example.com}").isFor("home@example.com"))
        let server = SignatureRecord(
            id: "s", name: "pm@x.com", text: "", addresses: "pm@x.com",
            server: .init(accountId: "acc", identityId: "2", email: "pm@x.com"))
        #expect(server.isFor("pm@x.com") && !server.isFor("me@x.com"))
    }

    @Test func signatureHistory() throws {
        try store.recordSignatureUsage(recipient: "Bob@x.com", fromEmail: "me@a.com", signatureId: "long", isReply: false, isTop: false, at: Date(timeIntervalSince1970: 1))
        try store.recordSignatureUsage(recipient: "bob@x.com", fromEmail: "me@a.com", signatureId: "short", isReply: true, isTop: true, at: Date(timeIntervalSince1970: 2))
        try store.recordSignatureUsage(recipient: "carol@x.com", fromEmail: "me@a.com", signatureId: "short", isReply: true, isTop: false, at: Date(timeIntervalSince1970: 3))
        #expect(try store.lastSignatureUsage(recipient: "bob@x.com")! == ("short", true))
        #expect(try store.lastSignatureUsage(recipient: "bob@x.com", isReply: false)! == ("long", false))
        #expect(try store.lastSignatureUsage(recipient: "dave@x.com") == nil)
        #expect(try store.mostUsedSignature(fromEmail: "ME@a.com") == "short")
        try store.resetSignatureUsage()
        #expect(try store.mostUsedSignature(fromEmail: "me@a.com") == nil)
    }

    @Test func contentTypeConditionsTestTheMessagesParts() throws {
        try upsert([
            message("1", from: "notifications@calendly.com", at: 100), message("2", from: "a@x.com", at: 200),
        ])
        let ids = try store.messageIDs(scope: .allMessages)  // newest first
        try store.saveBody(messageId: ids[1], MessageBody(html: nil, text: "Invite"), parts: [
            MessagePart(blobId: "c", cid: nil, type: "text/calendar", name: "invite.ics", size: 10),
        ])
        try store.saveBody(messageId: ids[0], MessageBody(html: nil, text: "Logo"), parts: [
            MessagePart(blobId: "p", cid: nil, type: "image/png", name: nil, size: 10),
        ])
        func find(_ field: SmartField, _ op: SmartOperator, _ value: String) throws -> [Int64] {
            try store.messageIDs(scope: .allMessages, search: .rule(field, op, value))
        }
        #expect(try find(.contentTypeSubtype, .is, "Calendar") == [ids[1]])
        #expect(try find(.contentTypeType, .is, "image") == [ids[0]])
        #expect(try find(.contentType, .is, "text/calendar") == [ids[1]])
        #expect(try find(.contentTypeName, .endsWith, ".ics") == [ids[1]])
        #expect(try find(.contentTypeSubtype, .isNot, "calendar") == [ids[0]])
        #expect(try store.fieldValues(.contentTypeSubtype, sources: SmartSources()) == ["calendar", "png"])
    }

    @Test func mailboxListsBringInAccountsAsTheirMatchSays() {
        // Busy: Gmail's account, which AGENT-095 (a smart mailbox) brings in.
        let leaf: (String) -> Set<String>? = { key in
            switch key {
            case "account:gmail", "smart:95": ["gmail"]
            case "account:alice": []  // names an account, not a busy one
            default: nil  // names none: Inbox, All Messages
            }
        }
        func rule(_ key: String, _ op: SmartOperator = .is) -> SmartCondition { .rule(.mailbox, op, key) }
        // Imbox: All of [Other ▸ Inbox, None of [AGENT-095]]: Gmail's mail stays out.
        let imbox = SmartSources(root: .compound(.all, [rule("within:role:inbox|smart:7"), .compound(.none, [rule("smart:95")])]))
        #expect(imbox.accounts(bringingIn: leaf).isEmpty)
        #expect(SmartSources(root: .compound(.any, [rule("role:inbox"), rule("smart:95")])).accounts(bringingIn: leaf) == ["gmail"])
        #expect(SmartSources(root: .compound(.all, [rule("account:gmail"), rule("smart:95")])).accounts(bringingIn: leaf) == ["gmail"])
        // Inbox names no account, so it doesn't limit an All: AGENT-095 (All of [Inbox, the group]) spins.
        #expect(SmartSources(root: .compound(.all, [rule("account:gmail"), rule("role:inbox")])).accounts(bringingIn: leaf) == ["gmail"])
        #expect(SmartSources(root: .compound(.all, [rule("role:inbox"), rule("smart:95")])).accounts(bringingIn: leaf) == ["gmail"])
        // An account that isn't busy does: only its mail.
        #expect(SmartSources(root: .compound(.all, [rule("account:alice"), rule("smart:95")])).accounts(bringingIn: leaf).isEmpty)
        #expect(SmartSources(root: .compound(.any, [rule("role:inbox")])).namedAccounts(bringingIn: leaf) == nil)
        #expect(SmartSources(root: .compound(.any, [rule("account:gmail", .isNot)])).accounts(bringingIn: leaf).isEmpty)
        #expect(SmartSources(root: .compound(.any, [.rule(.mailbox, .is, "account:gmail", enabled: false)])).accounts(bringingIn: leaf).isEmpty)
    }

    /// The identities are kept between reads (the toolbar asks many times a second), and every write to
    /// the accounts or identities shows in the next read.
    @Test func keptIdentitiesFollowEveryChange() throws {
        try store.replaceIdentities(accountId: "acc", [("1", "", "me@example.com")])
        #expect(try store.identities().map(\.email) == ["me@example.com"])
        #expect(try store.identities().map(\.email) == ["me@example.com"])  // kept
        try store.replaceIdentities(accountId: "acc", [("1", "", "me@example.com"), ("2", "", "pm@x.com")])
        #expect(try store.identities().map(\.email) == ["me@example.com", "pm@x.com"])
        var disabled = account
        disabled.isEnabled = false
        try store.save(disabled)
        #expect(try store.identities().isEmpty)
        try store.save(account)
        #expect(try store.identities().count == 2)
        try store.deleteAccount(id: account.id)
        #expect(try store.identities().isEmpty)
    }

    @Test func theFullNameIsTheIdentitiesName() throws {
        try store.replaceIdentities(accountId: "acc", [
            ("1", "Contact@x.com", "contact@x.com"), ("2", "", "me@example.com"), ("3", "Ada", "ada@x.com"),
        ])
        func names() throws -> [String: String] { Dictionary(uniqueKeysWithValues: try store.identities().map { ($0.email, $0.name) }) }
        #expect(try names() == ["contact@x.com": "Contact@x.com", "me@example.com": "", "ada@x.com": "Ada"])  // no Full Name
        var named = account
        named.fullName = "SHS Home"
        try store.save(named)
        #expect(try names() == ["contact@x.com": "SHS Home", "me@example.com": "SHS Home", "ada@x.com": "SHS Home"])
    }

    @Test func archiveFolderWithoutRoleIsUsed() throws {
        func box(_ id: String, _ name: String, role: String? = nil, parent: String? = nil) -> IncomingMailbox {
            IncomingMailbox(remoteId: id, parentRemoteId: parent, name: name, role: role, sortOrder: 0, totalEmails: 0, unreadEmails: 0)
        }
        try store.applyMailboxes(
            accountId: "acc", upserts: [box("in", "Inbox", role: "inbox"), box("x", "Archive", parent: "in"), box("a", "Archive")],
            destroyed: [], replaceAll: true)
        #expect(try store.mailbox(accountId: "acc", role: "archive")?.remoteId == "a")  // top level, by name
        #expect(try store.mailbox(accountId: "acc", role: "archive")?.roleInferred == true)
        try store.applyMailboxes(accountId: "acc", upserts: [box("a", "Archive")], destroyed: [], replaceAll: false)
        #expect(try store.mailbox(accountId: "acc", role: "archive")?.remoteId == "a")  // kept after a sync
        #expect(try store.mailbox(accountId: "acc", role: "archive")?.roleInferred == true)
        try store.applyMailboxes(accountId: "acc", upserts: [box("z", "Old Mail", role: "archive")], destroyed: [], replaceAll: false)
        #expect(try store.mailboxes().filter { $0.role == "archive" }.map(\.remoteId) == ["z"])  // the server's wins
        #expect(try store.mailboxes().filter { $0.roleInferred }.isEmpty)
    }

    @Test func mailboxTypeMovesTheRole() throws {
        func box(_ id: String, _ name: String, role: String? = nil) -> IncomingMailbox {
            IncomingMailbox(remoteId: id, parentRemoteId: nil, name: name, role: role, sortOrder: 0, totalEmails: 0, unreadEmails: 0)
        }
        try store.applyMailboxes(
            accountId: "acc", upserts: [box("in", "Inbox", role: "inbox"), box("a", "Archive"), box("p", "Projects")],
            destroyed: [], replaceAll: true)
        func id(_ remoteId: String) throws -> Int64 { try #require(store.mailboxes().first { $0.remoteId == remoteId }).id }
        try store.setMailboxRole(id: id("a"), role: "archive")  // made the server's: no longer by its name only
        #expect(try store.mailbox(accountId: "acc", role: "archive")?.roleInferred == false)
        try store.setMailboxRole(id: id("p"), role: "archive")
        #expect(try store.mailboxes().filter { $0.role == "archive" }.map(\.remoteId) == ["p"])  // one at a time
        try store.setMailboxRole(id: id("p"), role: nil)
        #expect(try store.mailboxes().filter { $0.role == "archive" }.isEmpty)
    }

    @Test func deletedMailboxesTakeOnlyTheirOwnMessages() throws {
        try store.applyMailboxes(accountId: "acc", upserts: [
            IncomingMailbox(remoteId: "w", parentRemoteId: nil, name: "Work", role: nil, sortOrder: 0, totalEmails: 0, unreadEmails: 0),
            IncomingMailbox(remoteId: "wc", parentRemoteId: "w", name: "Done", role: nil, sortOrder: 0, totalEmails: 0, unreadEmails: 0),
        ], destroyed: [], replaceAll: false)
        var both = message("3", from: "a@x.com", box: "w", at: 300)
        both.mailboxRemoteIds = ["w", "in"]
        try upsert([message("1", from: "a@x.com", box: "w", at: 100), message("2", from: "a@x.com", box: "wc", at: 200), both])
        let ids = Dictionary(uniqueKeysWithValues: try store.mailboxes().map { ($0.remoteId, $0.id) })
        let work = try store.messages(inMailboxes: [ids["w"]!, ids["wc"]!])
        #expect(work.count == 3)
        #expect(Set(work.onlyThere) == ["1", "2"])  // the one also in Inbox stays
        let done = try store.messages(inMailboxes: [ids["wc"]!])
        #expect(done.count == 1 && done.onlyThere == ["2"])
    }

    @Test func threadsGroupConversations() {
        typealias T = MailStore.ThreadInput
        // Sorted newest first: c2 (replies to c1), b2 (replies to a), c1, a, d (alone).
        let rows = [
            T(id: 5, at: 50, seen: true, messageId: "c2", inReplyTo: "c1"), T(id: 4, at: 40, seen: false, messageId: "b2", inReplyTo: "a"),
            T(id: 3, at: 30, seen: true, messageId: "c1"), T(id: 2, at: 20, seen: true, messageId: "a"),
            T(id: 1, at: 10, seen: true, messageId: "d"),
        ]
        let keys = MailStore.threadKeys(rows)
        let (t1, t2, t3) = (keys[2]!, keys[3]!, keys[1]!)
        #expect(keys[4] == t1 && keys[5] == t2 && Set([t1, t2, t3]).count == 3)
        let open = MailStore.thread(rows, expanded: [t1, t2, t3])
        #expect(open.map(\.id) == [3, 5, 2, 4, 1])  // each thread where it first sorts, oldest message first
        #expect(open.map(\.depth) == [0, 1, 0, 1, 0])
        #expect(open.map(\.size) == [2, 1, 2, 1, 1])
        #expect(open.first { $0.id == 2 }?.anyUnread == true)  // its reply is unread
        #expect(MailStore.thread(rows, expanded: [t2]).map(\.id) == [3, 5, 2, 1])
        #expect(MailStore.thread(rows, expanded: []).map(\.id) == [3, 2, 1])  // threads start collapsed
    }

    @Test func threadsMarkAFlaggedReplyOnTheMessagesAboveIt() {
        typealias T = MailStore.ThreadInput
        // a, answered by b (flagged), answered by c; d answers a too. The first message is flagged in e's thread.
        let rows = [
            T(id: 1, at: 10, seen: true, messageId: "a"), T(id: 2, at: 20, seen: true, flagged: true, messageId: "b", inReplyTo: "a"),
            T(id: 3, at: 30, seen: true, messageId: "c", inReplyTo: "b"), T(id: 4, at: 40, seen: true, messageId: "d", inReplyTo: "a"),
            T(id: 5, at: 50, seen: true, flagged: true, messageId: "e"), T(id: 6, at: 60, seen: true, messageId: "f", inReplyTo: "e"),
        ]
        let keys = MailStore.threadKeys(rows)
        let flagged = { (rows: [MailStore.ThreadedRow]) in rows.filter(\.flaggedReply).map(\.id) }
        #expect(flagged(MailStore.thread(rows, expanded: [])) == [1])  // e's own flag isn't a reply's
        #expect(flagged(MailStore.thread(rows, expanded: [keys[1]!])) == [1])  // b's flag is its own
        // Under b, c isn't flagged; nothing under d.
        #expect(flagged(MailStore.thread(rows, expanded: [keys[1]!], opened: [2])) == [1])
        let unflagged = rows.map { var row = $0; row.flagged = row.id == 3; return row }
        #expect(flagged(MailStore.thread(unflagged, expanded: [keys[1]!])) == [1, 2])  // c, under b
        // And how many replies each stands for: b, c and d under a; c under b.
        #expect(MailStore.thread(rows, expanded: [keys[1]!]).map(\.replyCount) == [3, 1, 0, 1])
    }

    /// a, answered by b, answered by c (unread); d answers a. Opening the thread shows b folded: it
    /// stands for c, so it carries the unread mark, as the thread's first row does while closed.
    @Test func threadsMarkAnUnreadReplyOnTheMessagesAboveIt() {
        typealias T = MailStore.ThreadInput
        let rows = [
            T(id: 1, at: 10, seen: true, messageId: "a"), T(id: 2, at: 20, seen: true, messageId: "b", inReplyTo: "a"),
            T(id: 3, at: 30, seen: false, messageId: "c", inReplyTo: "b"), T(id: 4, at: 40, seen: true, messageId: "d", inReplyTo: "a"),
        ]
        let key = MailStore.threadKeys(rows)[1]!
        let unread = { (rows: [MailStore.ThreadedRow]) in rows.filter(\.anyUnread).map(\.id) }
        #expect(unread(MailStore.thread(rows, expanded: [])) == [1])
        #expect(unread(MailStore.thread(rows, expanded: [key])) == [1, 2])  // not d, with nothing under it
        #expect(unread(MailStore.thread(rows, expanded: [key], opened: [2])) == [1, 2, 3])  // c itself
        let read = rows.map { var row = $0; row.seen = true; return row }
        #expect(unread(MailStore.thread(read, expanded: [key])).isEmpty)
    }

    @Test func threadsSortedByDateGoWhereTheirNewestMessageIs() {
        typealias T = MailStore.ThreadInput
        // Oldest first: a (answered today by a3), b, c, a3. The new reply brings thread a to the bottom,
        // next to the new mail, not up where a was.
        let rows = [
            T(id: 1, at: 10, seen: true, messageId: "a"), T(id: 2, at: 20, seen: true, messageId: "b"),
            T(id: 3, at: 30, seen: true, messageId: "c"), T(id: 4, at: 40, seen: false, messageId: "a3", inReplyTo: "a"),
        ]
        #expect(MailStore.thread(rows, expanded: [], placeAtNewest: true).map(\.id) == [2, 3, 1])
        #expect(MailStore.thread(rows, expanded: []).map(\.id) == [1, 2, 3])
        // A closed thread shows its newest message's date.
        #expect(MailStore.thread(rows, expanded: []).first { $0.id == 1 }?.newestAt == 40)
        // Newest first it already sorts there.
        #expect(MailStore.thread(rows.reversed(), expanded: [], placeAtNewest: true).map(\.id) == [1, 3, 2])
    }

    @Test func threadsNestReplies() {
        typealias T = MailStore.ThreadInput
        // a ← b ← d, a ← c (by References only), and e replying to a message not in the list.
        let rows = [
            T(id: 1, at: 10, seen: true, messageId: "a"),
            T(id: 2, at: 20, seen: true, messageId: "b", inReplyTo: "a"),
            T(id: 3, at: 30, seen: true, messageId: "c", references: ["a"]),
            T(id: 4, at: 40, seen: true, messageId: "d", inReplyTo: "b"),
            T(id: 5, at: 50, seen: true, messageId: "e", inReplyTo: "missing"),
        ]
        let t = MailStore.threadKeys(rows)[1]!
        let tree = MailStore.thread(rows.reversed(), expanded: [t], opened: [2])
        #expect(tree.map(\.id) == [5, 1, 2, 4, 3])  // e, whose parent isn't listed, is a thread of its own
        #expect(tree.map(\.depth) == [0, 0, 1, 2, 1])
        #expect(tree.map(\.hasReplies) == [false, true, true, false, false])  // chevrons on 1 and 2
        // Branches start folded too: without opening 2, its reply (4) is hidden, not its siblings.
        #expect(MailStore.thread(rows, expanded: [t]).map(\.id) == [1, 2, 3, 5])
        // A loop of In-Reply-To headers still lists every message once, as one thread.
        let loop = [
            T(id: 1, at: 10, seen: true, messageId: "x", inReplyTo: "y"),
            T(id: 2, at: 20, seen: true, messageId: "y", inReplyTo: "x"),
        ]
        let l = MailStore.threadKeys(loop)
        #expect(l[1] == l[2])
        #expect(Set(MailStore.thread(loop, expanded: [l[1]!]).map(\.id)) == [1, 2])
    }

    @Test func fuzzyMatchFindsLettersInOrder() {
        let postmasterInbox = ["postmaster@mail.example Inbox", "Inbox postmaster@mail.example"]
        #expect(FuzzyMatch.score("postin", in: postmasterInbox) != nil)  // MailMate's example
        #expect(FuzzyMatch.score("post in", in: postmasterInbox) != nil)
        #expect(FuzzyMatch.score("inpost", in: postmasterInbox) != nil)  // either order of account and name
        #expect(FuzzyMatch.score("postzin", in: postmasterInbox) == nil)  // no z anywhere
        // Tighter matches rank first: postmaster's Inbox before an Inbox whose account just has the letters.
        let loose = ["peter.ostwald@xample.com Inbox", "Inbox peter.ostwald@xample.com"]
        #expect(FuzzyMatch.score("postin", in: postmasterInbox)! < FuzzyMatch.score("postin", in: loose)!)
        #expect(FuzzyMatch.score("arch", in: ["Unified Archive"])! < FuzzyMatch.score("arch", in: ["Unified Search Results"])!)
        #expect(FuzzyMatch.score("", in: ["x"]) == 0)
    }

    @Test func ancestorsLeadFromTheFirstMessage() {
        typealias T = MailStore.ThreadInput
        let rows = [
            T(id: 1, at: 10, seen: true, messageId: "a"),
            T(id: 2, at: 20, seen: true, messageId: "b", inReplyTo: "a"),
            T(id: 3, at: 30, seen: true, messageId: "c", inReplyTo: "b"),
            T(id: 4, at: 40, seen: true, messageId: "x", inReplyTo: "y"),
            T(id: 5, at: 50, seen: true, messageId: "y", inReplyTo: "x"),
        ]
        #expect(MailStore.ancestors(of: 3, in: rows) == [1, 2])
        #expect(MailStore.ancestors(of: 1, in: rows).isEmpty)
        #expect(MailStore.ancestors(of: 4, in: rows) == [5])  // a loop stops where it comes back
    }

    @Test func threadsFollowOnlyTheDirectParentInTheList() {
        typealias T = MailStore.ThreadInput
        // The Inbox of the MailMate example: Phil's message (a), your reply in Sent (b, not listed), and
        // Phil's answer (c) whose References name both. MailMate keeps a and c apart in the Inbox.
        let inbox = [
            T(id: 1, account: "x", at: 10, seen: true, messageId: "a"),
            T(id: 3, account: "x", at: 30, seen: true, messageId: "c", inReplyTo: "b", references: ["a", "b"]),
        ]
        let keys = MailStore.threadKeys(inbox)
        #expect(keys[1] != keys[3])
        // With the reply listed (as in the Correspondence pane), all three are one thread.
        let all = inbox + [T(id: 2, account: "x", at: 20, seen: true, messageId: "b", inReplyTo: "a", references: ["a"])]
        let allKeys = MailStore.threadKeys(all)
        #expect(Set(allKeys.values).count == 1)
        #expect(MailStore.thread(all, expanded: [allKeys[1]!], opened: [2]).map(\.depth) == [0, 1, 2])
        // The same Message-ID in another account doesn't link across accounts.
        let other = [T(id: 1, account: "x", at: 10, seen: true, messageId: "a"), T(id: 2, account: "y", at: 20, seen: true, inReplyTo: "a")]
        let otherKeys = MailStore.threadKeys(other)
        #expect(otherKeys[1] != otherKeys[2])
    }

    @Test func submailboxScopes() throws {
        try upsert([
            message("1", from: "a@x.com", at: 100, keywords: ["$flagged"]),
            message("2", from: "b@x.com", box: "tr", at: 200, keywords: ["$flagged"]),
            message("3", from: "c@x.com", at: 300),
        ])
        let inbox = try #require(try store.mailboxes().first { $0.role == "inbox" })
        #expect(try store.messageIDs(scope: .flaggedInMailbox(inbox.id)).count == 1)
        #expect(try store.messageIDs(scope: .flaggedInAccount("acc")).count == 2)
        #expect(try store.messageIDs(scope: .allInAccount("acc")).count == 2)  // not the one in Trash
        let counts = try store.counts(flaggedByMailbox: true)
        #expect(counts.flaggedByMailbox[inbox.id] == 1)
        #expect(counts.flaggedByAccount["acc"] == 2)
    }

    @Test func correspondenceStaysWithTheAddressUsed() throws {
        try upsert([
            message("1", from: "ada@x.com", to: "me@example.com", at: 100),
            message("2", from: "ada@x.com", to: "alias@example.com", at: 200),
            message("3", from: "me@example.com", to: "ada@x.com", box: "se", at: 300),
        ])
        let me: Set = ["me@example.com", "alias@example.com"]
        let ids = try store.messageIDs(scope: .allMessages, sort: MessageSort(key: .receivedAt, ascending: true))
        #expect(try store.myAddress(in: ids[0], myAddresses: me) == "me@example.com")
        #expect(try store.myAddress(in: ids[1], myAddresses: me) == "alias@example.com")
        #expect(try store.myAddress(in: ids[2], myAddresses: me) == "me@example.com")
        #expect(Set(try store.correspondenceIDs(email: "ada@x.com", via: "me@example.com")) == [ids[0], ids[2]])
        #expect(try store.correspondenceIDs(email: "ada@x.com", via: "alias@example.com") == [ids[1]])
        #expect(try store.correspondenceIDs(email: "ada@x.com").count == 3)  // none of mine: everything
    }

    @Test func partsAndRemoteAllowList() throws {
        try upsert([message("1", from: "a@x.com", at: 100)])
        let id = try #require(store.messageIDs(scope: .allMessages).first)
        try store.saveBody(messageId: id, MessageBody(html: "<img src=cid:Logo@X>", text: nil), parts: [
            MessagePart(blobId: "B1", cid: "<Logo@X>", type: "image/png", name: "logo.png", size: 10)
        ])
        #expect(try store.part(messageId: id, cid: "logo@x")?.part.blobId == "B1")
        #expect(try store.part(messageId: id, cid: "<LOGO@x>")?.accountId == "acc")
    }

    @Test func downloadQueueIsNewestFirstAndResetsOnBlobChange() throws {
        try store.upsertMessages(accountId: "acc", [
            message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", at: 300), message("3", from: "c@x.com", at: 200),
        ])
        let pending = try store.pendingDownloads(accountId: "acc", limit: 10)
        #expect(pending.map(\.remoteId) == ["2", "3", "1"])
        #expect(pending.allSatisfy { !$0.hasBody })

        try store.setDownloadState(1, messageIds: pending.map(\.id))
        #expect(try store.pendingDownloads(accountId: "acc", limit: 10).isEmpty)
        #expect(try store.downloadProgress(accountId: "acc") == (3, 3))

        // Same blob: stays downloaded. New blob (message content replaced): queued again.
        try store.upsertMessages(accountId: "acc", [message("2", from: "b@x.com", at: 300, keywords: ["$seen"])])
        #expect(try store.pendingDownloads(accountId: "acc", limit: 10).isEmpty)
        var changed = message("1", from: "a@x.com", at: 100)
        changed.blobId = "new-blob"
        try store.upsertMessages(accountId: "acc", [changed])
        #expect(try store.pendingDownloads(accountId: "acc", limit: 10).map(\.remoteId) == ["1"])

        try store.setDownloadState(2, messageIds: [pending[2].id])
        #expect(try store.pendingDownloads(accountId: "acc", limit: 10).isEmpty)
        try store.retryFailedDownloads()
        #expect(try store.pendingDownloads(accountId: "acc", limit: 10).count == 1)
    }

    @Test func downloadedMessagesShowUpAndEchoesWriteNothing() throws {
        try store.upsertMessages(accountId: "acc", [message("1", from: "a@x.com", at: 100)])
        let id = try #require(store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1"])["1"])
        let count = Counter()
        let observation = store.observeChanges { count.increment() }
        defer { observation.cancel() }

        // Its body is bookkeeping; being downloaded shows it.
        try store.saveBody(messageId: id, MessageBody(html: nil, text: "full body"))
        #expect(count.value == 0)
        try store.setDownloadState(1, messageIds: [id])
        #expect(count.value == 1)

        // The server reporting it unchanged (an echo of a change made here) writes nothing.
        try store.upsertMessages(accountId: "acc", [message("1", from: "a@x.com", at: 100)])
        #expect(count.value == 1)
        try store.setKeyword("$seen", true, messageIds: [id])
        #expect(count.value == 2)
        try store.upsertMessages(accountId: "acc", [message("1", from: "a@x.com", at: 100, keywords: ["$seen"])])
        #expect(count.value == 2)
        // Its downloaded text stays searchable through it all.
        #expect(try store.messageIDs(scope: .allMessages, search: .quickSearch("full body")) == [id])

        // A change made elsewhere comes through: the keyword, and new addresses (searchable).
        try store.upsertMessages(accountId: "acc", [message("1", from: "a@x.com", to: "zed@x.com", at: 100)])
        #expect(count.value == 3)
        #expect(try store.unreadIDs(scope: .allMessages) == [id])
        #expect(try store.messageIDs(scope: .allMessages, search: .quickSearch("zed")) == [id])
        #expect(try store.messageIDs(scope: .allMessages, search: .quickSearch("full body")) == [id])
    }

    @Test func mailboxCountsFollowChangesMadeHere() throws {
        try upsert([
            message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", at: 200, keywords: ["$seen"]),
            message("3", from: "c@x.com", box: "tr", at: 300),
        ])
        try store.recountMailboxes(accountId: "acc")  // as the server counts them
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2", "3"])
        let boxes = Dictionary(uniqueKeysWithValues: try store.mailboxes().map { ($0.remoteId, $0.id) })
        func counts() throws -> [String: [Int]] {
            Dictionary(uniqueKeysWithValues: try store.mailboxes().map { ($0.remoteId, [$0.totalEmails, $0.unreadEmails]) })
        }
        /// The counts as changed here, and as a recount from the messages has them, after `change`.
        func expectRecounted(_ change: () throws -> Void, _ expected: [String: [Int]]) throws {
            try change()
            let changed = try counts()
            try store.recountMailboxes(accountId: "acc")
            #expect(changed == expected)
            #expect(try counts() == expected)
        }
        try expectRecounted({ try store.setKeyword("$seen", true, messageIds: [ids["1"]!]) },
                            ["in": [2, 0], "tr": [1, 1], "se": [0, 0]])
        try expectRecounted({ try store.setKeyword("$seen", false, messageIds: [ids["1"]!, ids["2"]!]) },
                            ["in": [2, 2], "tr": [1, 1], "se": [0, 0]])
        try expectRecounted({ try store.moveMessages([ids["1"]!, ids["3"]!], toMailboxId: boxes["se"]!) },
                            ["in": [1, 1], "tr": [0, 0], "se": [2, 2]])
        try expectRecounted({ try store.setMailboxes([ids["1"]!: [boxes["in"]!, boxes["tr"]!], ids["2"]!: []]) },
                            ["in": [1, 1], "tr": [1, 1], "se": [1, 1]])
    }

    @Test func countsOfAFewMessagesPerList() throws {
        try upsert([
            message("1", from: "a@payoneer.com", at: 100), message("2", from: "b@x.com", at: 200),
            message("3", from: "c@payoneer.com", box: "tr", at: 300),
        ])
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2", "3"])
        let payoneer = try store.createSmartMailbox(name: "Payoneer", parentId: nil)
        var definition = SmartDefinition(sources: SmartSources(scopes: [MessageScope.allMessages.key]))
        definition.condition = .compound(.all, [.rule(.fromDomain, .is, "payoneer.com")])
        try store.updateSmartMailbox(id: payoneer, definition: definition)
        let unread = try store.createSmartMailbox(name: "Unread", parentId: nil)
        definition.condition = .compound(.all, [.rule(.status, .is, SmartStatus.unread.rawValue)])
        try store.updateSmartMailbox(id: unread, definition: definition)

        let all = [ids["1"]!, ids["2"]!, ids["3"]!]
        // Trash is outside All Messages; a list picking messages by being read can't be worked out so.
        #expect(try store.counts(of: all, in: [.smart(payoneer), .allMessages, .role("trash"), .smart(unread)])
            == [1, 2, 1, nil])
        #expect(try store.counts(of: [ids["2"]!], in: [.smart(payoneer), .everything]) == [0, 1])
    }

    @Test func smartCountsFollowWhatChanges() throws {
        try store.save(AccountRecord(id: "acc2", name: "Other", sessionURL: "http://x", username: "two@example.com", authKind: .basic))
        try store.applyMailboxes(accountId: "acc2", upserts: [
            IncomingMailbox(remoteId: "in", parentRemoteId: nil, name: "Inbox", role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 0),
        ], destroyed: [], replaceAll: true)
        try upsert([
            message("1", from: "a@vendor.com", at: 100, subject: "Your invoice"), message("2", from: "b@x.com", at: 200),
            message("3", from: "c@vendor.com", box: "tr", at: 300), message("4", from: "d@x.com", at: 400, keywords: ["$seen"]),
            message("5", from: "e@x.com", at: Date().timeIntervalSince1970),
        ])
        try store.upsertMessages(accountId: "acc2", [message("6", from: "f@vendor.com", at: 500)])
        let other = try store.messageIDsByRemoteID(accountId: "acc2", remoteIds: ["6"])
        try store.setDownloadState(1, messageIds: Array(other.values))
        var ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2", "3", "4", "5"])
        let boxes = Dictionary(uniqueKeysWithValues: try store.mailboxes().filter { $0.accountId == "acc" }.map { ($0.remoteId, $0.id) })

        func smart(_ name: String, parent: Int64? = nil, _ definition: SmartDefinition) throws -> Int64 {
            let id = try store.createSmartMailbox(name: name, parentId: parent)
            try store.updateSmartMailbox(id: id, definition: definition)
            return id
        }
        var byAccount = SmartSplit()
        (byAccount.byValue, byAccount.field) = (true, .account)
        let vendors = try smart("Vendors", SmartDefinition(
            sources: SmartSources(scopes: [MessageScope.allMessages.key]), condition: .compound(.all, [.rule(.fromDomain, .is, "vendor.com")]),
            split: byAccount))
        // One counted from its submailboxes' messages (a text search among them), one that can't be (its
        // submailbox lists it), one that changes with time, one by keyword.
        let money = try smart("Money", SmartDefinition(sources: SmartSources(scopes: [], includeSubmailboxes: true)))
        _ = try smart("Invoices", parent: money, SmartDefinition(condition: .compound(.all, [.rule(.subject, .contains, "invoice")])))
        _ = try smart("Receipts", parent: money, SmartDefinition(condition: .compound(.all, [.rule(.unquoted, .contains, "receipt")])))
        let loop = try smart("Loop", SmartDefinition(
            sources: SmartSources(scopes: [MessageScope.role("inbox").key], includeSubmailboxes: true),
            condition: .compound(.all, [.rule(.status, .is, SmartStatus.flagged.rawValue)])))
        _ = try smart("Back", parent: loop, SmartDefinition(sources: SmartSources(scopes: [MessageScope.smart(loop).key, "all"])))
        let recent = try smart("Recent", SmartDefinition(condition: .compound(.all, [.rule(.sent, .withinLast, "1")])))
        _ = try smart("Labelled", SmartDefinition(condition: .compound(.all, [.rule(.keyword, .is, "$label1")])))

        #expect(store.includedSubmailboxes(of: money)?.count == 2 && store.includedSubmailboxes(of: loop) == nil)

        let counter = try SmartCounter(store: store)
        func expectCounted(_ change: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) throws {
            try change()
            try counter.refresh()
            #expect(try counter.mismatches() == [], sourceLocation: sourceLocation)
        }
        try expectCounted {}
        #expect(counter.unreadCount(smart: vendors) == 2 && counter.unreadCount(smart: money) == 1 && counter.unreadCount(smart: recent) == 1)
        #expect(try counter.values(smart: vendors, field: .account).map { "\($0.value) \($0.unread)" } == ["Other 1", "Test 1"])
        try expectCounted { try store.setKeyword("$seen", true, messageIds: [ids["1"]!, ids["2"]!]) }
        #expect(counter.unreadCount(smart: vendors) == 1 && counter.unreadCount(smart: money) == 0)
        try expectCounted { try store.setKeyword("$flagged", true, messageIds: [ids["2"]!, ids["4"]!]) }
        try expectCounted { try store.moveMessages([ids["2"]!, ids["3"]!], toMailboxId: boxes["in"]!) }
        try expectCounted { try store.setKeyword("$label1", true, messageIds: [ids["4"]!]) }
        // A message changed here and then by the server before the counts are taken (the server's change
        // is an upsert, whose own conflict handling SQLite applies to the triggers it fires).
        try expectCounted {
            try store.setKeyword("$seen", false, messageIds: [ids["4"]!])
            try store.upsertMessages(accountId: "acc", [message("4", from: "d@x.com", at: 400, keywords: ["$seen", "$flagged"])])
        }
        // New mail counts once it's downloaded; a text found in its body once that's here.
        try expectCounted { try store.upsertMessages(accountId: "acc", [message("7", from: "g@vendor.com", at: 700)]) }
        ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2", "3", "4", "5", "7"])
        try expectCounted { try store.setDownloadState(1, messageIds: [ids["7"]!]) }
        try expectCounted { try store.saveBody(messageId: ids["7"]!, MessageBody(html: nil, text: "Your receipt.")) }
        #expect(counter.unreadCount(smart: money) == 1)
        try expectCounted { try store.deleteMessages(accountId: "acc", remoteIds: ["3"]) }
        // A mailbox given another role (Trash's messages leave All Messages), smart mailboxes changed.
        try expectCounted {
            try store.applyMailboxes(accountId: "acc", upserts: [
                IncomingMailbox(remoteId: "se", parentRemoteId: nil, name: "Sent", role: "trash", sortOrder: 0, totalEmails: 0, unreadEmails: 0),
            ], destroyed: [], replaceAll: false)
            try store.moveMessages([ids["7"]!], toMailboxId: boxes["se"]!)
        }
        try expectCounted {
            try store.updateSmartMailbox(id: vendors, definition: SmartDefinition(
                condition: .compound(.all, [.rule(.fromDomain, .is, "x.com")]), split: byAccount))
        }
        try expectCounted { try store.deleteSmartMailbox(id: money) }
    }

    @Test func searchFollowsChangesWithoutAStoredCopy() throws {
        try upsert([message("1", from: "ann@x.com", at: 100, subject: "Quarterly figures")])
        let id = try #require(try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1"])["1"])
        try store.saveBody(messageId: id, MessageBody(html: nil, text: "Numbers attached.\n> earlier draft"))
        func found(_ field: SmartField, _ text: String) throws -> Bool {
            try store.messageIDs(scope: .allMessages, search: .rule(field, .contains, text)).contains(id)
        }
        #expect(try found(.body, "attached") && found(.body, "draft") && found(.quoted, "draft") && !found(.unquoted, "draft"))
        #expect(try found(.headersOrUnquoted, "quarterly") && found(.headersOrUnquoted, "ann"))

        // A new subject: the old one isn't found, the text still is.
        try upsert([message("1", from: "ann@x.com", at: 100, subject: "Annual report")])
        #expect(try !found(.headersOrUnquoted, "quarterly") && found(.headersOrUnquoted, "annual"))
        #expect(try found(.body, "attached") && found(.quoted, "draft") && found(.headersOrText, "ann"))

        try store.deleteMessages(accountId: "acc", remoteIds: ["1"])
        #expect(try store.dbPool.read { db in try Int.fetchOne(db, sql: "SELECT count(*) FROM message_fts WHERE message_fts MATCH 'annual'") } == 0)
    }

    @Test func bodiesAreKeptCompressed() throws {
        try upsert([message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", at: 200), message("3", from: "c@x.com", at: 300)])
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2", "3"])
        let html = "<p>" + String(repeating: "Your invoice is attached. ", count: 200) + "</p>"
        try store.saveBody(messageId: ids["1"]!, MessageBody(html: html, text: "Your invoice"))
        func kinds(_ id: Int64) throws -> [String] {
            try store.dbPool.read { db in
                try Row.fetchOne(db, sql: "SELECT typeof(html), typeof(text) FROM message_body WHERE messageId = ?", arguments: [id])
                    .map { [$0[0], $0[1]] } ?? []
            }
        }
        #expect(try kinds(ids["1"]!) == ["blob", "blob"])
        #expect(try store.body(messageId: ids["1"]!).map { [$0.html, $0.text] } == [html, "Your invoice"])
        #expect(try store.messageIDs(scope: .allMessages, search: .quickSearch("invoice")).contains(ids["1"]!))

        // Stored before bodies were compressed (a store from a backup): read as they are.
        try store.dbPool.write { db in
            try db.execute(sql: "INSERT INTO message_body (messageId, html, text, fetchedAt) VALUES (?, ?, NULL, 0)",
                           arguments: [ids["2"]!, html])
        }
        #expect(try store.body(messageId: ids["2"]!).map { [$0.html, $0.text] } == [html, nil])
        try store.saveBody(messageId: ids["2"]!, MessageBody(html: "", text: nil))
        #expect(try kinds(ids["2"]!) == ["text", "null"])  // nothing to compress

        // The space that frees given back to the disk, when there's enough of it.
        try store.saveBody(messageId: ids["3"]!, MessageBody(html: nil, text: (0..<200_000).map { "x\($0)" }.joined()))
        try store.deleteMessages(accountId: "acc", remoteIds: ["3"])
        let file = store.directory.appendingPathComponent("mail.sqlite")
        func size() throws -> Int { try FileManager.default.attributesOfItem(atPath: file.path)[.size] as! Int }
        try store.dbPool.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
        let before = try size()
        #expect(try !store.compactIfWorthwhile())  // not 100 MB of it
        #expect(try store.compactIfWorthwhile(minimum: 0))
        #expect(try size() < before)
        #expect(try !store.compactIfWorthwhile(minimum: 0))  // none left
        #expect(try store.body(messageId: ids["1"]!)?.html == html)
    }

    @Test func rawMessagesAreKeptAsGzipFiles() throws {
        let blobs = store.blobs
        let message = Data("From: a@x.com\r\nSubject: Hi\r\n\r\n".utf8 + Array(repeating: UInt8(ascii: "x"), count: 50_000))
        try blobs.write(message, accountId: "acc", blobId: "m1")
        let file = blobs.url(accountId: "acc", blobId: "m1")
        #expect(file.lastPathComponent == "m1.eml.gz")
        #expect(try Data(contentsOf: file).prefix(2) == Data([0x1f, 0x8b]))
        #expect(blobs.read(accountId: "acc", blobId: "m1") == message && blobs.contains(accountId: "acc", blobId: "m1"))
        for data in [Data(), Data((0..<1_000_000).map { _ in UInt8.random(in: 0...255) })] {
            #expect(try Gzip.decompress(Gzip.compress(data)) == data)
        }

        // Any gzip tool reads them, and they read what one writes.
        func gzip(_ arguments: [String], input: Data) throws -> Data {
            let process = Process(), stdin = Pipe(), stdout = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            (process.arguments, process.standardInput, process.standardOutput) = (arguments, stdin, stdout)
            try process.run()
            stdin.fileHandleForWriting.write(input)
            try stdin.fileHandleForWriting.close()
            let output = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return output
        }
        #expect(try gzip(["-dc"], input: Data(contentsOf: file)) == message)
        #expect(try Gzip.decompress(gzip(["-c"], input: message)) == message)

        // One stored before (a store from a backup): read as it is, replaced when written again, removed
        // either way.
        let plain = blobs.plainURL(accountId: "acc", blobId: "m2")
        try FileManager.default.createDirectory(at: plain.deletingLastPathComponent(), withIntermediateDirectories: true)
        try message.write(to: plain)
        #expect(blobs.read(accountId: "acc", blobId: "m2") == message && blobs.contains(accountId: "acc", blobId: "m2"))
        try blobs.write(message, accountId: "acc", blobId: "m2")
        #expect(!FileManager.default.fileExists(atPath: plain.path) && blobs.read(accountId: "acc", blobId: "m2") == message)
        try message.write(to: plain)
        blobs.remove(accountId: "acc", blobId: "m2")
        #expect(!blobs.contains(accountId: "acc", blobId: "m2"))
    }

    @Test func deletedMessagesTakeTheirFilesAlong() throws {
        var shared = message("3", from: "c@x.com", at: 300)
        shared.blobId = "b1"  // the server shares one blob between two messages
        try upsert([message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", at: 200), shared])
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2", "3"])
        for blob in ["b1", "b2"] { try store.blobs.write(Data("raw".utf8), accountId: "acc", blobId: blob) }
        try store.saveBody(messageId: ids["2"]!, MessageBody(html: nil, text: "Hi"), parts: [
            MessagePart(blobId: "p2", cid: nil, type: "image/png", name: "a.png", size: 3),
        ])
        try store.blobs.writePart(Data("png".utf8), accountId: "acc", blobId: "p2")
        func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

        try store.deleteMessages(accountId: "acc", remoteIds: ["1", "2"])
        #expect(!exists(store.blobs.url(accountId: "acc", blobId: "b2")))
        #expect(!exists(store.blobs.partURL(accountId: "acc", blobId: "p2")))
        #expect(exists(store.blobs.url(accountId: "acc", blobId: "b1")))  // message 3 still has it
    }

    @Test func backfillChecksUseTheirIndexes() throws {
        // What each JMAP round looks for: found from what's missing, not by reading every message.
        let checks = [
            ("referencesHeader IS NULL", "message_missing_references"), ("recipientGroupsFetched = 0", "message_missing_groups"),
            ("sentAt IS NOT NULL AND sentZone IS NULL", "message_missing_zone"),
        ]
        for (condition, index) in checks {
            let plan = try store.dbPool.read { db in
                try Row.fetchAll(
                    db, sql: "EXPLAIN QUERY PLAN SELECT remoteId FROM message WHERE accountId = ? AND \(condition) LIMIT ?",
                    arguments: ["acc", 500]
                ).map { $0["detail"] as String }.joined()
            }
            #expect(plan.contains(index), "\(condition): \(plan)")
        }
    }

    @Test func keywordsAndMailboxesByRemoteID() throws {
        try upsert([message("1", from: "a@x.com", at: 100, keywords: ["$seen", "$answered"]), message("2", from: "b@x.com", at: 200)])
        var state = try store.keywordsAndMailboxes(accountId: "acc", remoteIds: ["1", "2", "gone"])
        #expect(state["1"]?.keywords == ["$seen", "$answered"] && state["1"]?.mailboxes == ["in"])
        #expect(state["2"]?.keywords == [] && state["gone"] == nil)

        let count = Counter()
        let observation = store.observeChanges { count.increment() }
        defer { observation.cancel() }
        // Unread and flagged, into Trash; keywords not managed ($answered) stay.
        try store.setKeywordsAndMailboxes(
            accountId: "acc", ["1": (["$flagged"], ["tr"]), "2": ([], ["in"])], among: ["$seen", "$flagged"])
        state = try store.keywordsAndMailboxes(accountId: "acc", remoteIds: ["1", "2"])
        #expect(state["1"]?.keywords == ["$flagged", "$answered"] && state["1"]?.mailboxes == ["tr"])
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1"])
        #expect(try store.marks(ids: [ids["1"]!]).first.map { [$0.seen, $0.flagged] } == [false, true])
        #expect(count.value == 1)
        // Nothing different: nothing written.
        try store.setKeywordsAndMailboxes(accountId: "acc", ["2": ([], ["in"])], among: ["$seen", "$flagged"])
        #expect(count.value == 1)
    }

    @Test func messagesShowOnceDownloaded() throws {
        try store.upsertMessages(accountId: "acc", [message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", at: 200)])
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2"])
        #expect(try store.messageIDs(scope: .allMessages).isEmpty)
        #expect(try store.count(scope: .role("inbox"), counting: .unread) == 0)
        #expect(try store.downloadCounts(scope: .allMessages) == (0, 2))

        try store.setDownloadState(1, messageIds: [ids["2"]!])
        #expect(try store.messageIDs(scope: .allMessages) == [ids["2"]!])
        #expect(try store.count(scope: .role("inbox"), counting: .unread) == 1)
        #expect(try store.correspondenceIDs(email: "a@x.com").isEmpty)
        // One that couldn't be downloaded shows as far as it's known.
        try store.setDownloadState(2, messageIds: [ids["1"]!])
        #expect(try store.messageIDs(scope: .allMessages) == [ids["2"]!, ids["1"]!])
        #expect(try store.correspondenceIDs(email: "a@x.com") == [ids["1"]!])
        #expect(try store.downloadCounts(scope: .allMessages) == (1, 2))
    }

    @Test func countsAndScopeKeys() throws {
        try upsert([
            message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", at: 200, keywords: ["$seen"]),
            message("3", from: "c@x.com", box: "tr", at: 300),
        ])
        #expect(try store.count(scope: .role("inbox"), counting: .unread) == 1)
        #expect(try store.count(scope: .role("inbox"), counting: .all) == 2)
        #expect(try store.count(scope: .account("acc"), counting: .all) == 3)
        #expect(try store.count(scope: .role("inbox"), counting: .flagged) == 0)
        #expect(try store.count(scope: .role("inbox"), counting: .unreplied) == 2)
        // A mailbox with its submailboxes: each message once, also where the lists overlap.
        #expect(try store.count(scopes: [.role("inbox"), .account("acc")], counting: .all) == 3)
        #expect(try store.count(scopes: [.role("inbox"), .role("trash")], counting: .unread) == 2)
        for scope in [MessageScope.allMessages, .flagged, .role("inbox"), .mailbox(42), .account("A:B"),
                      .flaggedInMailbox(7), .flaggedInAccount("A:B"), .allInAccount("acc")] {
            #expect(MessageScope(key: scope.key) == scope)
        }
        #expect(MessageScope(key: "mailbox:x") == nil)
    }

    @Test func search() throws {
        try upsert([
            message("1", from: "a@x.com", at: 100, subject: "Quarterly planning"),
            message("2", from: "b@x.com", at: 200, subject: "Lunch"),
        ])
        #expect(try store.messageIDs(scope: .allMessages, search: .quickSearch("quart")).count == 1)
        #expect(try store.messageIDs(scope: .allMessages, search: .quickSearch("b@x")).count == 1)
        #expect(try store.messageIDs(scope: .allMessages, search: .quickSearch("\"oops")).isEmpty)
    }

    @Test func sortSubjectStripsReplyPrefixes() {
        #expect(MailStore.sortSubject("Re: Fwd: [3] Hello") == "[3] hello")
        #expect(MailStore.sortSubject("AW: RE[2]: Plan") == "plan")
    }

    @Test func perfIndexesAndTargetedLookups() throws {
        let plans: [(sql: String, args: StatementArguments, index: String)] = [
            ("SELECT blobId FROM message WHERE accountId = ? AND blobId = ?", ["acc", "b1"], "message_account_blob"),
            ("SELECT blobId FROM message_part WHERE blobId = ?", ["p1"], "message_part_blob"),
            ("SELECT threadId FROM message WHERE accountId = ? AND messageIdHeader = ? LIMIT 1", ["acc", "m@x"], "message_account_msgid"),
            ("SELECT id FROM message WHERE accountId = ? AND inReplyTo = ?", ["acc", "m@x"], "message_account_inreplyto"),
            ("SELECT id FROM message WHERE accountId = ? AND inReplyTo IS NULL AND referencesHeader IS NOT NULL AND referencesHeader <> ''", ["acc"], "message_account_ref_only"),
            ("SELECT 1 FROM message WHERE accountId = ? AND downloadState = 0 LIMIT 1", ["acc"], "message_download_pending"),
        ]
        for item in plans {
            let plan = try store.dbPool.read { db in
                try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN \(item.sql)", arguments: item.args)
                    .map { $0["detail"] as String }.joined()
            }
            #expect(plan.contains(item.index), "\(item.sql): \(plan)")
        }

        try store.upsertMessages(accountId: "acc", [message("1", from: "a@x.com", at: 100), message("2", from: "b@x.com", at: 200)])
        #expect(try store.hasPendingDownloads(accountId: "acc"))
        #expect(try store.existingRemoteIDs(accountId: "acc", among: ["1", "3"]) == ["1"])
        #expect(try store.existingRemoteIDs(accountId: "acc", among: []).isEmpty)
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["1", "2"])
        try store.setDownloadState(1, messageIds: Array(ids.values))
        #expect(try !store.hasPendingDownloads(accountId: "acc"))

        // Batched details(ids:) matches detail(id:) for every message, ignoring missing IDs.
        #expect(try store.details(ids: []).isEmpty)
        let batch = try store.details(ids: [ids["1"]!, ids["2"]!, 999_999])
        #expect(batch.count == 2)
        for id in ids.values {
            let single = try #require(try store.detail(id: id))
            let batched = try #require(batch[id])
            #expect(batched.id == single.id)
            #expect(batched.accountId == single.accountId)
            #expect(batched.remoteId == single.remoteId)
            #expect(batched.subject == single.subject)
            #expect(batched.receivedAt == single.receivedAt)
            #expect(batched.sentAt == single.sentAt)
            #expect(batched.addresses.map(\.email) == single.addresses.map(\.email))
            #expect(batched.addresses.map(\.role) == single.addresses.map(\.role))
        }
    }

    @Test func phase3StoreBatchesThreadsRecountsAndFlagOnlyChanges() async throws {
        // Add an empty mailbox alongside the fixture's inbox/trash/sent.
        try store.applyMailboxes(accountId: "acc", upserts: [
            IncomingMailbox(remoteId: "in", parentRemoteId: nil, name: "Inbox", role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 0),
            IncomingMailbox(remoteId: "se", parentRemoteId: nil, name: "Sent", role: "sent", sortOrder: 1, totalEmails: 0, unreadEmails: 0),
            IncomingMailbox(remoteId: "tr", parentRemoteId: nil, name: "Trash", role: "trash", sortOrder: 2, totalEmails: 0, unreadEmails: 0),
            IncomingMailbox(remoteId: "empty", parentRemoteId: nil, name: "Empty", role: nil, sortOrder: 3, totalEmails: 0, unreadEmails: 0),
        ], destroyed: [], replaceAll: true)

        func msg(
            _ remoteId: String, subject: String, box: String, seen: Bool,
            msgId: String? = nil, inReplyTo: String? = nil, refs: [String] = [], at: Double
        ) -> IncomingMessage {
            IncomingMessage(
                remoteId: remoteId, threadId: "t\(remoteId)", blobId: "b\(remoteId)",
                mailboxRemoteIds: [box], keywords: seen ? ["$seen"] : [], size: 100,
                receivedAt: Date(timeIntervalSince1970: at), sentAt: Date(timeIntervalSince1970: at),
                messageIdHeader: msgId, inReplyTo: inReplyTo,
                subject: subject, preview: subject, hasAttachment: false,
                addresses: [.init(role: .from, name: "Alice", email: "alice@x.com"), .init(role: .to, name: nil, email: "me@example.com")],
                references: refs
            )
        }

        // Thread topology:
        //   r1 (root, msgId="root@x")
        //   r2 (inReplyTo="root@x", msgId="child@x")
        //   r3 (references-only, inReplyTo=nil, refs=["root@x", "child@x"], msgId="refonly@x")
        //   r4 (inReplyTo="missing@x", msgId="sib1@x") & r5 (inReplyTo="missing@x", msgId="sib2@x")
        //   r6 (unrelated)
        try store.upsertMessages(accountId: "acc", [
            msg("r1", subject: "Alpha", box: "in", seen: false, msgId: "root@x", at: 100),
            msg("r2", subject: "Re: Alpha", box: "in", seen: true, msgId: "child@x", inReplyTo: "root@x", at: 200),
            msg("r3", subject: "Re: Alpha ref", box: "se", seen: false, msgId: "refonly@x", inReplyTo: nil, refs: ["root@x", "child@x"], at: 300),
            msg("r4", subject: "Sib 1", box: "in", seen: false, msgId: "sib1@x", inReplyTo: "missing@x", at: 400),
            msg("r5", subject: "Sib 2", box: "se", seen: true, msgId: "sib2@x", inReplyTo: "missing@x", at: 500),
            msg("r6", subject: "Other", box: "se", seen: true, msgId: "other@x", at: 600),
        ])

        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["r1", "r2", "r3", "r4", "r5", "r6"])

        // 1. Batched saveBodiesAsync + markDownloaded + FTS indexing.
        try await store.saveBodiesAsync([
            .init(
                messageId: ids["r1"]!,
                body: MessageBody(html: "<p>UniqueNeedleOne html</p>", text: "UniqueNeedleOne plain body"),
                parts: [.init(blobId: "b1", cid: nil, type: "application/pdf", name: "doc.pdf", size: 42)]
            ),
            .init(
                messageId: ids["r2"]!,
                body: MessageBody(html: nil, text: "Second body text")
            ),
        ], markDownloaded: true)

        let body1 = try #require(try store.body(messageId: ids["r1"]!))
        #expect(body1.text == "UniqueNeedleOne plain body")
        #expect(body1.html == "<p>UniqueNeedleOne html</p>")
        let parts1 = try store.parts(messageId: ids["r1"]!)
        #expect(parts1.count == 1 && parts1[0].name == "doc.pdf")
        let ftsHits = try store.messageIDs(scope: .allMessages, search: .quickSearch("UniqueNeedleOne"))
        #expect(ftsHits == [ids["r1"]!])
        // r1 & r2 were marked downloaded; r3..r6 are still pending until we mark them.
        #expect(try store.downloadProgress(accountId: "acc") == (2, 6))
        try store.setDownloadState(1, messageIds: [ids["r3"]!, ids["r4"]!, ids["r5"]!, ids["r6"]!])

        // 2. recountMailboxes single-pass accuracy (including empty mailbox).
        try store.recountMailboxes(accountId: "acc")
        let boxes = Dictionary(uniqueKeysWithValues: try store.mailboxes().filter { $0.accountId == "acc" }.map { ($0.remoteId, $0) })
        #expect(boxes["in"]?.totalEmails == 3 && boxes["in"]?.unreadEmails == 2)
        #expect(boxes["se"]?.totalEmails == 3 && boxes["se"]?.unreadEmails == 1)
        #expect(boxes["empty"]?.totalEmails == 0 && boxes["empty"]?.unreadEmails == 0)

        // 3. Indexed BFS threadMembers matches root + inReplyTo + references-only, and missing-parent siblings.
        let t1 = Set(try store.threadMembers(of: ids["r1"]!))
        #expect(t1 == Set([ids["r1"]!, ids["r2"]!, ids["r3"]!]))
        let t3 = Set(try store.threadMembers(of: ids["r3"]!))
        #expect(t3 == t1)
        let t4 = Set(try store.threadMembers(of: ids["r4"]!))
        #expect(t4 == Set([ids["r4"]!, ids["r5"]!]))
        let t6 = Set(try store.threadMembers(of: ids["r6"]!))
        #expect(t6 == Set([ids["r6"]!]))

        // 4. SmartCounter flag-only updates skip non-flag SQL re-eval while still updating unread counts.
        let ftsSmart = try store.createSmartMailbox(name: "Needle", parentId: nil)
        try store.updateSmartMailbox(id: ftsSmart, definition: SmartDefinition(
            sources: SmartSources(scopes: [MessageScope.allMessages.key]),
            condition: .compound(.all, [.rule(.unquoted, .contains, "UniqueNeedleOne")])))
        let flaggedSmart = try store.createSmartMailbox(name: "Flagged", parentId: nil)
        try store.updateSmartMailbox(id: flaggedSmart, definition: SmartDefinition(
            sources: SmartSources(scopes: [MessageScope.allMessages.key]),
            condition: .compound(.all, [.rule(.status, .is, SmartStatus.flagged.rawValue)])))

        let counter = try SmartCounter(store: store)
        try counter.refresh()
        #expect(counter.unreadCount(smart: ftsSmart) == 1)
        #expect(counter.unreadCount(smart: flaggedSmart) == 0)
        #expect(try counter.mismatches() == [])

        // Idle takeChangedMessages short-circuits cleanly.
        let idle = try store.takeChangedMessages()
        #expect(idle.full.isEmpty && idle.flagOnly.isEmpty && !idle.mailboxesChanged)

        // Mark r1 as seen + flagged + custom keyword via setKeywordsAndMailboxes(..., among: nil).
        try store.setKeywordsAndMailboxes(
            accountId: "acc",
            ["r1": (keywords: ["$seen", "$flagged", "$custom"], mailboxes: ["in"])],
            among: nil
        )
        try counter.refresh()
        #expect(counter.unreadCount(smart: ftsSmart) == 0)
        #expect(counter.unreadCount(smart: flaggedSmart) == 0)
        #expect(try counter.mismatches() == [])

        // Verify addresses were NOT wiped and custom keyword was written.
        let detail1 = try #require(try store.detail(id: ids["r1"]!))
        #expect(detail1.addresses.map(\.email) == ["alice@x.com", "me@example.com"])
        let kws = try await store.dbPool.read { db in
            try String.fetchAll(db, sql: "SELECT keyword FROM message_keyword WHERE messageId = ?", arguments: [ids["r1"]!])
        }
        #expect(Set(kws) == Set(["$seen", "$flagged", "$custom"]))
    }

    @Test func phase4FuzzyPreparedCachingPendingCountsAndUnreadChunk() throws {
        // 1. FuzzyMatch.Prepared + Query + Scratch matches FuzzyMatch.score across ASCII & Unicode inputs.
        let candidates = [
            ["postmaster@mail.example Inbox", "Inbox postmaster@mail.example", "postmaster ▸ Inbox"],
            ["peter.ostwald@xample.com Inbox", "Inbox peter.ostwald@xample.com", "peter ▸ Inbox"],
            ["Café Archive", "Archive Café", "Work ▸ Café Archive"],
            ["Unified Search Results"],
        ]
        let prepared = candidates.map(FuzzyMatch.Prepared.init)
        var scratch = FuzzyMatch.Scratch()
        for q in ["", "postin", "post in", "inpost", "postzin", "café", "arch", "CAF ARCH"] {
            let parsed = FuzzyMatch.Query(q)
            for (texts, prep) in zip(candidates, prepared) {
                #expect(FuzzyMatch.score(parsed, in: prep, scratch: &scratch) == FuzzyMatch.score(q, in: texts))
            }
        }

        // 2. myAddresses() caching + invalidation on replaceIdentities & jmapIdentitiesByEmail().
        #expect(try store.myAddresses() == ["me@example.com"])
        try store.replaceIdentities(accountId: "acc", [
            (remoteId: "id1", name: "Me", email: "Alias@Example.com"),
            (remoteId: "id2", name: "Work", email: "work@example.com"),
        ])
        #expect(try store.myAddresses() == ["me@example.com", "alias@example.com", "work@example.com"])
        let jmapByEmail = try store.jmapIdentitiesByEmail()
        #expect(jmapByEmail["alias@example.com"]?.identityId == "id1")
        #expect(jmapByEmail["work@example.com"]?.identityId == "id2")

        // 3. pendingDownloadCounts short-circuits to nil when nothing is pending, and unreadIDs(among:) scopes cleanly.
        try store.upsertMessages(accountId: "acc", [
            message("p1", from: "a@x.com", at: 100),
            message("p2", from: "b@x.com", at: 200, keywords: ["$seen"]),
        ])
        let ids = try store.messageIDsByRemoteID(accountId: "acc", remoteIds: ["p1", "p2"])
        let c0 = try #require(try store.pendingDownloadCounts(scope: .allMessages))
        #expect(c0 == (0, 2))
        try store.setDownloadState(1, messageIds: [ids["p1"]!])
        let c1 = try #require(try store.pendingDownloadCounts(scope: .allMessages))
        #expect(c1 == (1, 2))
        try store.setDownloadState(1, messageIds: [ids["p2"]!])
        #expect(try store.pendingDownloadCounts(scope: .allMessages) == nil)
        #expect(try store.unreadIDs(among: [ids["p1"]!, ids["p2"]!]) == [ids["p1"]!])
        #expect(try store.unreadIDs(among: []).isEmpty)
    }

    @Test func smartSubmailboxListingUsesCounterAndPrimaryKeyPlan() throws {
        // Two accounts so by-account, by-Source-Account, and by-Source-Mailbox submailboxes each have distinct subsets.
        try store.save(AccountRecord(
            id: "acc2", name: "Work", sessionURL: "https://example.com", username: "w@example.com", authKind: .basic))
        try store.applyMailboxes(accountId: "acc2", upserts: [
            IncomingMailbox(remoteId: "in2", parentRemoteId: nil, name: "Inbox", role: "inbox", sortOrder: 0, totalEmails: 0, unreadEmails: 0),
        ], destroyed: [], replaceAll: false)

        try upsert([
            message("m1", from: "a@x.com", at: 100, subject: "Invoice #1"),
            message("m2", from: "b@x.com", at: 200, subject: "Newsletter"),
        ])
        let acc2Msgs = [
            message("w1", from: "c@x.com", box: "in2", at: 300, subject: "Invoice #2"),
            message("w2", from: "d@x.com", box: "in2", at: 400, subject: "Invoice #3", keywords: ["$seen"]),
        ]
        try store.upsertMessages(accountId: "acc2", acc2Msgs)
        let acc2Ids = Array(try store.messageIDsByRemoteID(accountId: "acc2", remoteIds: ["w1", "w2"]).values)
        try store.setDownloadState(1, messageIds: acc2Ids)

        let smartID = try store.createSmartMailbox(name: "Invoices", parentId: nil)
        var def = SmartDefinition(sources: SmartSources(scopes: ["all"]))
        def.condition = .compound(.all, [.rule(.subject, .contains, "invoice")])
        def.split.byValue = true
        def.split.field = .mailbox
        def.split.byAccount = true
        try store.updateSmartMailbox(id: smartID, definition: def)

        // Baseline without SmartCounter attached.
        let scopes: [MessageScope] = [
            .smart(smartID),
            .smartAccount(smartID, "acc"),
            .smartAccount(smartID, "acc2"),
            .smartAccount(smartID, "missing"),
            .smartValue(smartID, .account, "Work"),
            .smartValue(smartID, .mailbox, "Inbox \u{2013} Work"),
            .smartAccountValue(smartID, "acc2", .mailbox, "Inbox \u{2013} Work"),
        ]
        let expected = try scopes.map { try store.messageIDs(scope: $0) }
        let expectedValues = try store.smartValues(id: smartID, field: .mailbox)

        let counter = try SmartCounter(store: store)
        try counter.refresh()

        for (scope, exp) in zip(scopes, expected) {
            #expect(try store.messageIDs(scope: scope) == exp, "mismatch for \(scope)")
            let threaded = try store.threadedMessages(scope: scope, sort: .newestFirst)
            #expect(threaded.newestId == (try store.newestMessageID(scope: scope)))
        }
        let actualValues = try counter.values(smart: smartID, field: .mailbox).map { $0.value }
        let expectedValueNames = expectedValues.map { $0.value }
        #expect(actualValues == expectedValueNames)

        // Verify SQLite uses INTEGER PRIMARY KEY via json_each (NOT message_thread accountId scan or full table scan)
        // for .smartAccount, .smartValue(.account), .smartValue(.mailbox), and .smartAccountValue.
        for scope in [
            MessageScope.smartAccount(smartID, "acc2"),
            .smartValue(smartID, .account, "Work"),
            .smartValue(smartID, .mailbox, "Inbox \u{2013} Work"),
            .smartAccountValue(smartID, "acc2", .mailbox, "Inbox \u{2013} Work"),
        ] {
            let (whereSQL, args) = store.listingFilter(scope: scope, search: nil)
            let plan = try store.dbPool.read { db in
                try Row.fetchAll(
                    db, sql: "EXPLAIN QUERY PLAN SELECT m.id FROM message m WHERE \(whereSQL) ORDER BY m.receivedAt DESC",
                    arguments: args
                ).map { $0["detail"] as String }.joined(separator: " | ")
            }
            #expect(plan.contains("INTEGER PRIMARY KEY"), "\(scope): \(plan)")
            #expect(!plan.contains("message_thread"), "\(scope): \(plan)")
            #expect(!plan.contains("SCAN m"), "\(scope): \(plan)")
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

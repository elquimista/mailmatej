import Foundation
import GRDB

/// Smart mailboxes' unread counts and by-account submailboxes, kept from what each write changed
/// rather than counted anew: a refresh tests just the messages written since the last one against
/// every smart mailbox's conditions (milliseconds), where counting anew takes a query per smart
/// mailbox over all of its mail (hundreds of milliseconds, more as mail grows).
///
/// One per store (it takes the store's notes of what changed), refreshed by one caller at a time.
public final class SmartCounter: @unchecked Sendable {
    private let store: MailStore
    private let lock = NSLock()
    /// Counting everything anew (seconds in a big store): a list doesn't wait for it.
    private let recounting = AtomicBool(false)

    /// What each smart mailbox's messages are tested with: its conditions, as SQL for all mail and for a
    /// few messages; for one that includes its submailboxes' messages, its own (`smartOwnFilter`) when
    /// theirs can be added here (`includes`).
    private struct Test: @unchecked Sendable {
        var all: (sql: String, args: StatementArguments)
        var few: (sql: String, args: [(any DatabaseValueConvertible)?])
        var includes: [Int64]
        /// Whether this filter tests flags/keywords (`isSeen`, `isFlagged`, `isAnswered`, `message_keyword`).
        /// Filters where this is false skip SQL re-evaluation on flag/keyword-only writes.
        var dependsOnFlags: Bool

        static func checksFlags(_ sql: String) -> Bool {
            sql.contains("isSeen") || sql.contains("isFlagged") || sql.contains("isAnswered") || sql.contains("message_keyword")
        }
    }

    private var tests: [Int64: Test] = [:]
    /// The messages (shown) each test picks, as of the last refresh: changed in place (the only copy).
    private var picked: [Int64: Set<Int64>] = [:]
    /// The messages of each smart mailbox that includes its submailboxes': its test's and theirs.
    private var composed: [Int64: Set<Int64>] = [:]
    /// Smart mailboxes whose messages change without any being written (see `MailStore.SQLNotes`):
    /// listed anew at each refresh.
    private var volatile: Set<Int64> = []
    private var unread: Set<Int64> = []
    /// Each shown message's account (an index into `accountIDs`).
    private var accountOf: [Int64: Int32] = [:]
    private var accountIDs: [String] = []
    private var accountIndex: [String: Int32] = [:]
    private var accountNames: [String: String] = [:]
    /// The catalog it was counted from, and when it was last counted anew.
    private var counted: (generation: Int, at: MonotonicClock.Instant)?
    /// Smart mailboxes some of whose messages changed in the last refresh (joined, left, or were marked).
    private var touched: Set<Int64> = []
    private var values: [ValuesKey: [(value: String, unread: Int)]] = [:]
    /// `accounts(smart:)`, as of the last refresh that touched each.
    private var accountCounts: [Int64: [(accountId: String, unread: Int)]] = [:]

    private struct ValuesKey: Hashable {
        let id: Int64
        let field: SmartField
        let account: String?
    }

    /// All Messages and All / Junk / Deleted, kept as smart mailboxes are (under ids none has): their
    /// unread counts are the sidebar's too. One that lists every shown message has no test (its unread
    /// messages are `unread`).
    private static let scopes: [(scope: MessageScope, id: Int64)] = [(.allMessages, -1), (.everything, -2)]

    /// More changed messages than this are counted anew, which is quicker then.
    static let retestLimit = 5_000
    /// Counted anew this often anyway.
    let recountInterval: CompatDuration

    public init(store: MailStore, recountingEvery recountInterval: CompatDuration = .seconds(600)) throws {
        self.store = store
        self.recountInterval = recountInterval
        try store.noteChangedMessages()
        store.counterSlot.counter = self  // the store lists smart mailboxes from here
    }

    /// Brings the counts up to date with the store.
    public func refresh() throws {
        try lock.withLock {
            do {
                _ = try update(recounting: true)
                let rows = try store.dbPool.read { db in try Row.fetchAll(db, sql: "SELECT id, name FROM account") }
                let names: [String: String] = Dictionary(rows.map { ($0["id"], $0["name"]) }, uniquingKeysWith: { a, _ in a })
                if names != accountNames { values = [:] }  // values by Mailbox name their accounts
                accountNames = names
            } catch {
                counted = nil  // changes taken but not counted: anew next time
                throw error
            }
        }
    }

    /// A smart mailbox's messages as of now (optionally narrowed to one or more accounts), for listing
    /// it (the changes since the last refresh taken in first), or nil when that would take counting
    /// everything anew (left to the next refresh then), while it's counting everything anew, or on the
    /// main thread while a refresh is under way (a list doesn't wait for those). Its count anew every
    /// `recountInterval` (a check, not a need) waits for the next refresh, so a quiet spell doesn't leave
    /// lists to their conditions.
    public func members(listing id: Int64, account: String? = nil) -> Set<Int64>? {
        members(listing: id, accounts: account.map { [$0] })
    }

    public func members(listing id: Int64, accounts: Set<String>?) -> Set<Int64>? {
        if recounting.load() {
            Self.debugWhy("counting anew")
            return nil
        }
        guard Thread.isMainThread ? lock.try() : lock.lock(before: Date(timeIntervalSinceNow: 1)) else {
            Self.debugWhy("busy counting")
            return nil
        }
        defer { lock.unlock() }
        guard let counted else {
            Self.debugWhy("not counted yet")
            return nil
        }
        #if DEBUG
            let generation = store.smartCatalog.generation
        #endif
        do {
            guard try update(recounting: false) else {
                #if DEBUG
                    Self.debugWhy(generation != counted.generation ? "smart mailboxes reloaded since its count" : "a renamed mailbox or many changes")
                #endif
                return nil
            }
        } catch {
            self.counted = nil
            Self.debugWhy("\(error)")
            return nil
        }
        return members(id, accounts: accounts)
    }

    private static func debugWhy(_ reason: @autoclosure () -> String) {
        #if DEBUG
            if ProcessInfo.processInfo.environment["MMJ_DEBUG_TIMING"] != nil { NSLog("MMJ timing: the counter can't list: \(reason())") }
        #endif
    }

    /// Takes the changes since the last update in: tests them, or counts everything anew when that's
    /// needed and `recounting` (else leaves it to the next refresh, returning false). Counting anew because
    /// `recountInterval` passed is left to a refresh: the changes still test right.
    private func update(recounting: Bool) throws -> Bool {
        let generation = store.smartCatalog.generation
        let changed = try store.takeChangedMessages()  // before reading: what follows is in the next
        let totalChanged = changed.full.count + changed.flagOnly.count
        if let counted, counted.generation == generation, !changed.mailboxesChanged, totalChanged <= Self.retestLimit,
            !recounting || counted.at.duration(to: .now) < recountInterval
        {
            try retest(full: Set(changed.full), flagOnly: Set(changed.flagOnly))
        } else if recounting {
            try recount(generation: generation)
        } else {
            counted = nil  // what was taken is counted anew, at the next refresh
            return false
        }
        values = values.filter { !touched.contains($0.key.id) }
        accountCounts = accountCounts.filter { !touched.contains($0.key) }
        return true
    }

    // MARK: Results (as of the last refresh)

    /// A smart mailbox's unread messages, as `MailStore.count(scope: .smart(id), counting: .unread)`.
    public func unreadCount(smart id: Int64) -> Int? {
        lock.withLock { members(id).map(unreadCount) }
    }

    /// All Messages' or All / Junk / Deleted's unread messages, as `MailStore.count(scope:counting: .unread)`
    /// (nil for other lists).
    public func unreadCount(scope: MessageScope) -> Int? {
        guard let id = Self.scopes.first(where: { $0.scope == scope })?.id else { return nil }
        return lock.withLock {
            guard counted != nil else { return nil }
            return members(id).map(unreadCount) ?? unread.count
        }
    }

    /// A smart mailbox's messages: those its test picks, and its included submailboxes'.
    private func members(_ id: Int64) -> Set<Int64>? {
        tests[id]?.includes.isEmpty == false ? composed[id] : picked[id]
    }

    /// A smart mailbox's messages, optionally narrowed in memory to one or more accounts.
    private func members(_ id: Int64, accounts: Set<String>?) -> Set<Int64>? {
        guard let set = members(id) else { return nil }
        guard let accounts else { return set }
        let indices = Set(accounts.compactMap { accountIndex[$0] })
        guard !indices.isEmpty else { return [] }
        return set.filter { accountOf[$0].map(indices.contains) == true }
    }

    private func unreadCount(_ set: Set<Int64>) -> Int {
        set.count < unread.count ? set.lazy.filter { self.unread.contains($0) }.count : unread.lazy.filter { set.contains($0) }.count
    }

    /// The accounts with messages in a smart mailbox, and their unread counts, as `MailStore.smartAccounts`.
    public func accounts(smart id: Int64) -> [(accountId: String, unread: Int)]? {
        lock.withLock {
            if let known = accountCounts[id] { return known }
            guard let set = members(id) else { return nil }
            let counts = unreadByAccount(set).map { (accountIDs[Int($0.key)], $0.value) }
            accountCounts[id] = counts
            return counts
        }
    }

    /// The unread messages among these in each account (by its index) that has any of them.
    private func unreadByAccount(_ set: Set<Int64>, only: Int32? = nil) -> [Int32: Int] {
        var counts: [Int32: Int] = [:]
        for message in set {
            guard let account = accountOf[message], only == nil || account == only else { continue }
            counts[account, default: 0] += unread.contains(message) ? 1 : 0
        }
        return counts
    }

    /// The values of `field` among a smart mailbox's messages (in one account), as `MailStore.smartValues`:
    /// accounts' names from here, other fields queried again only once its messages change.
    public func values(smart id: Int64, field: SmartField, account: String? = nil) throws -> [(value: String, unread: Int)] {
        try lock.withLock {
            let key = ValuesKey(id: id, field: field, account: account)
            if let known = values[key] { return known }
            if field == .account, let set = members(id) {
                guard account == nil || accountIndex[account!] != nil else { return [] }
                var byName: [String: (value: String, unread: Int)] = [:]
                for (index, unread) in unreadByAccount(set, only: account.flatMap { accountIndex[$0] }) {
                    guard let name = accountNames[accountIDs[Int(index)]], !name.isEmpty else { continue }
                    byName[name.lowercased(), default: (name, 0)].unread += unread
                }
                let named = byName.sorted { $0.key < $1.key }.map(\.value)
                values[key] = named
                return named
            }
            let fresh = try store.smartValues(
                id: id, field: field, account: account, memberIDs: members(id, accounts: account.map { [$0] }))
            values[key] = fresh
            return fresh
        }
    }

    // MARK: Counting

    private func recount(generation: Int) throws {
        recounting.store(true)
        defer { recounting.store(false) }
        var tests: [Int64: Test] = [:]
        var volatile = Set<Int64>()
        for record in store.smartCatalog.all {
            let id = record.id
            let notes = MailStore.SQLNotes()
            let whole = MailStore.$sqlNotes.withValue(notes) { store.smartFilter(id: id) }
            if notes.dependsOnNow || notes.dependsOnOtherMessages {
                volatile.insert(id)
                tests[id] = Test(all: (whole.0, StatementArguments(whole.1)), few: whole, includes: [], dependsOnFlags: true)
            } else if let includes = store.includedSubmailboxes(of: id) {
                let own = store.smartOwnFilter(id: id)
                let few = MailStore.$testingFewMessages.withValue(true) { store.smartOwnFilter(id: id) }
                tests[id] = Test(all: (own.0, StatementArguments(own.1)), few: few, includes: includes, dependsOnFlags: Test.checksFlags(few.0))
            } else {
                let few = MailStore.$testingFewMessages.withValue(true) { store.smartFilter(id: id) }
                tests[id] = Test(all: (whole.0, StatementArguments(whole.1)), few: few, includes: [], dependsOnFlags: Test.checksFlags(few.0))
            }
        }
        for (scope, id) in Self.scopes {
            let whole = store.filterParts(scope: scope, search: nil)
            guard whole.0 != "1" else { continue }  // every shown message
            let few = MailStore.$testingFewMessages.withValue(true) { store.filterParts(scope: scope, search: nil) }
            tests[id] = Test(all: (whole.0, StatementArguments(whole.1)), few: few, includes: [], dependsOnFlags: Test.checksFlags(few.0))
        }
        var picked: [Int64: Set<Int64>] = [:]
        var accounts: [(Int64, String)] = []
        let unread: Set<Int64>
        if tests.count >= 4 {
            // Parallelize independent smart-mailbox queries across GRDB's concurrent reader pool
            // so recounting doesn't pin one snapshot for seconds or stay single-core.
            let entries = Array(tests)
            let results = Locked<[(Int64, Set<Int64>)]>([])
            let firstError = Locked<Error?>(nil)
            let store = self.store
            DispatchQueue.concurrentPerform(iterations: entries.count) { i in
                if firstError.withLock({ $0 != nil }) { return }
                let (id, test) = entries[i]
                do {
                    let set = try store.dbPool.read { db in
                        try Int64.fetchSet(
                            db, sql: "SELECT m.id FROM message m WHERE (\(test.all.sql)) AND \(MailStore.shown)",
                            arguments: test.all.args)
                    }
                    results.withLock { $0.append((id, set)) }
                } catch {
                    firstError.withLock { if $0 == nil { $0 = error } }
                }
            }
            if let error = firstError.withLock({ $0 }) { throw error }
            for (id, set) in results.withLock({ $0 }) { picked[id] = set }
            unread = try store.dbPool.read { db in
                let rows = try Row.fetchCursor(db, sql: "SELECT m.id, m.accountId FROM message m WHERE \(MailStore.shown)")
                while let row = try rows.next() { accounts.append((row[0], row[1])) }
                return try Int64.fetchSet(db, sql: "SELECT m.id FROM message m WHERE NOT m.isSeen AND \(MailStore.shown)")
            }
        } else {
            unread = try store.dbPool.read { db in
                for (id, test) in tests {
                    picked[id] = try Int64.fetchSet(
                        db, sql: "SELECT m.id FROM message m WHERE (\(test.all.sql)) AND \(MailStore.shown)", arguments: test.all.args)
                }
                let rows = try Row.fetchCursor(db, sql: "SELECT m.id, m.accountId FROM message m WHERE \(MailStore.shown)")
                while let row = try rows.next() { accounts.append((row[0], row[1])) }
                return try Int64.fetchSet(db, sql: "SELECT m.id FROM message m WHERE NOT m.isSeen AND \(MailStore.shown)")
            }
        }
        self.tests = tests
        self.picked = picked
        composed = [:]
        self.volatile = volatile
        self.unread = unread
        accountOf = [:]
        accountOf.reserveCapacity(accounts.count)
        for (message, account) in accounts { accountOf[message] = intern(account) }
        values = [:]
        accountCounts = [:]
        compose(touched: Set(tests.keys))
        counted = (generation, .now)
    }

    /// Tests the messages changed since the last refresh against each smart mailbox (and lists anew
    /// those that change without them). Flag/keyword-only changes skip SQL evaluation for smart
    /// mailboxes whose conditions don't reference flags or keywords (including FTS queries).
    private func retest(full: Set<Int64>, flagOnly: Set<Int64>) throws {
        let allChanged = full.union(flagOnly)
        let flagTests = tests.keys.filter { !volatile.contains($0) && tests[$0]?.dependsOnFlags == true }
        let nonFlagTests = tests.keys.filter { !volatile.contains($0) && tests[$0]?.dependsOnFlags == false }
        var listed: [(id: Int64, sql: String, args: StatementArguments)] = []
        for id in volatile {
            let (sql, args) = store.smartFilter(id: id)  // as of now
            listed.append((id, sql, StatementArguments(args)))
        }
        guard !allChanged.isEmpty || !listed.isEmpty else { return compose(touched: []) }
        var found: [Int64: (account: String, seen: Bool)] = [:]
        var matching: [Int64: Set<Int64>] = [:]
        var fresh: [Int64: Set<Int64>] = [:]

        func runTests(_ testIDs: [Int64], on ids: Set<Int64>, in db: Database, recordMeta: Bool) throws {
            guard !ids.isEmpty else { return }
            let list = "[" + ids.map(String.init).joined(separator: ",") + "]"
            let chunks = testIDs.isEmpty ? (recordMeta ? [ArraySlice<Int>()] : []) : Array(testIDs.indices).chunked(40)
            for chunk in chunks {
                let few = chunk.map { tests[testIDs[$0]]!.few }
                let columns = few.map { ", coalesce(\($0.sql), 0)" }.joined()
                let rows = try Row.fetchCursor(
                    db,
                    sql: """
                        SELECT m.id, m.accountId, m.isSeen\(columns) FROM message m
                        WHERE m.id IN (SELECT value FROM json_each(?)) AND \(MailStore.shown)
                        """,
                    arguments: StatementArguments(few.flatMap(\.args) + [list]))
                while let row = try rows.next() {
                    let id: Int64 = row[0]
                    if recordMeta { found[id] = (row[1], row[2]) }
                    for (column, index) in chunk.enumerated() where row[3 + column] as Bool {
                        matching[testIDs[index], default: []].insert(id)
                    }
                }
            }
        }

        try store.dbPool.read { db in
            if !full.isEmpty && !flagOnly.isEmpty {
                // Full changes need all tests; flag-only changes only need flag-dependent tests + metadata.
                try runTests(flagTests, on: allChanged, in: db, recordMeta: true)
                try runTests(nonFlagTests, on: full, in: db, recordMeta: false)
            } else if !full.isEmpty {
                try runTests(flagTests + nonFlagTests, on: full, in: db, recordMeta: true)
            } else if !flagOnly.isEmpty {
                try runTests(flagTests, on: flagOnly, in: db, recordMeta: true)
            }
            for filter in listed {
                fresh[filter.id] = try Int64.fetchSet(
                    db, sql: "SELECT m.id FROM message m WHERE (\(filter.sql)) AND \(MailStore.shown)", arguments: filter.args)
            }
        }
        var touched = volatile
        for id in flagTests where picked[id] != nil {
            let matches = matching[id] ?? []
            guard !matches.isEmpty || !allChanged.isDisjoint(with: picked[id]!) else { continue }
            picked[id]!.subtract(allChanged)
            picked[id]!.formUnion(matches)
            touched.insert(id)
        }
        for id in nonFlagTests where picked[id] != nil {
            let membershipChanged = !full.isEmpty && (!(matching[id] ?? []).isEmpty || !full.isDisjoint(with: picked[id]!))
            if membershipChanged {
                picked[id]!.subtract(full)
                picked[id]!.formUnion(matching[id] ?? [])
                touched.insert(id)
            } else if !flagOnly.isEmpty && !flagOnly.isDisjoint(with: picked[id]!) {
                // Membership didn't change, but unread counts/values for this mailbox may have.
                touched.insert(id)
            }
        }
        for (id, set) in fresh { picked[id] = set }
        unread.subtract(allChanged)
        for id in allChanged {
            if let (account, seen) = found[id] {
                accountOf[id] = intern(account)
                if !seen { unread.insert(id) }
            } else {
                accountOf[id] = nil  // gone, or not shown
            }
        }
        compose(touched: touched)
    }

    /// `touched` from the tests whose picks changed (one including its submailboxes' messages is touched
    /// with them), and `composed` again for those touched.
    private func compose(touched changed: Set<Int64>) {
        var touched = Set<Int64>()
        var done = Set<Int64>()
        func compose(_ id: Int64) {
            guard done.insert(id).inserted else { return }
            let includes = tests[id]?.includes ?? []
            for child in includes {
                compose(child)
                if touched.contains(child) { touched.insert(id) }
            }
            if changed.contains(id) { touched.insert(id) }
            guard !includes.isEmpty, touched.contains(id) || composed[id] == nil else { return }
            var set = picked[id] ?? []
            for child in includes { set.formUnion(members(child) ?? []) }
            composed[id] = set
        }
        for id in tests.keys { compose(id) }
        self.touched = touched
    }

    #if DEBUG
        /// Where the counts differ from counting anew (for checking).
        public func mismatches() throws -> [String] {
            var wrong: [String] = []
            for id in store.smartCatalog.all.map(\.id).sorted() {
                let unread = try store.count(scope: .smart(id), counting: .unread)
                if unreadCount(smart: id) != unread { wrong.append("smart \(id) unread \(unreadCount(smart: id) ?? -1), not \(unread)") }
                let fresh = Dictionary(try store.smartAccounts(id: id).map { ($0.accountId, $0.unread) }, uniquingKeysWith: +)
                let kept = Dictionary((accounts(smart: id) ?? []).map { ($0.accountId, $0.unread) }, uniquingKeysWith: +)
                if kept != fresh { wrong.append("smart \(id) accounts \(kept), not \(fresh)") }
                let names = try store.smartValues(id: id, field: .account).map { "\($0.value) \($0.unread)" }
                let keptNames = try values(smart: id, field: .account).map { "\($0.value) \($0.unread)" }
                if keptNames != names { wrong.append("smart \(id) by account \(keptNames), not \(names)") }
            }
            for (scope, _) in Self.scopes {
                let unread = try store.count(scope: scope, counting: .unread)
                if unreadCount(scope: scope) != unread { wrong.append("\(scope.key) unread \(unreadCount(scope: scope) ?? -1), not \(unread)") }
            }
            return wrong
        }
    #endif

    private func intern(_ account: String) -> Int32 {
        if let index = accountIndex[account] { return index }
        let index = Int32(accountIDs.count)
        accountIDs.append(account)
        accountIndex[account] = index
        return index
    }
}

/// Where a store keeps its `SmartCounter` (weakly: the sidebar owns it).
final class CounterSlot: @unchecked Sendable {
    private let lock = NSLock()
    private weak var current: SmartCounter?

    var counter: SmartCounter? {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
}

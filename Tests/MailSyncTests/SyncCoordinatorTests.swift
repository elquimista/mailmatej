import Foundation
import MailStore
import Testing

@testable import MailSync

@Suite struct SyncCoordinatorTests {
    @Test func theTimedCheckLeavesAccountsToWorkingPush() {
        for now in [MonotonicClock.now, MonotonicClock.Instant(nanoseconds: 60_000_000_000)] {
            func left(signal: Int?, synced: Int?) -> Bool {  // seconds ago
                SyncCoordinator.leftToPush(
                    lastSignal: signal.map { now - .seconds($0) }, lastSynced: synced.map { now - .seconds($0) }, now: now)
            }
            #expect(left(signal: 20, synced: 300))  // push pinged lately: it brings the changes
            #expect(!left(signal: 120, synced: 300))  // silent for longer than its pings: checked
            #expect(!left(signal: 20, synced: 1900))  // half an hour since a sync: checked anyway
            #expect(!left(signal: nil, synced: 10))  // no push at all
            #expect(!left(signal: 5, synced: nil))  // not synced yet
        }
    }

    @Test func accountsWithWorkingPushAreStillAskedForChanges() {
        let now = MonotonicClock.now
        func due(signal: Int?, looked: Int?) -> Bool {  // seconds ago
            SyncCoordinator.stateCheckDue(
                lastSignal: signal.map { now - .seconds($0) }, lastLooked: looked.map { now - .seconds($0) }, now: now,
                interval: .seconds(30))
        }
        #expect(due(signal: 10, looked: 30))  // push works, but may not tell of everything
        #expect(due(signal: 10, looked: nil))  // back in the app: at once
        #expect(!due(signal: 10, looked: 29))  // looked (or synced) lately
        #expect(!due(signal: 120, looked: 300))  // push not working: synced every 20 s instead
        #expect(!due(signal: nil, looked: 300))
    }

    /// Fastmail's push says nothing of mail its spam filter files in Junk: one small request finds it.
    @Test func aChangePushDidNotTellOfIsFound() async throws {
        let server = StubJMAP.Server(conflicts: [:])  // its Email and Mailbox states are "1"
        let store = try MailStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try store.save(server.account)
        let sync = try server.engine(store: store)
        #expect(try await !sync.serverChanged())  // before the first sync

        try store.setSyncState("1", accountId: "a", type: "Email")
        try store.setSyncState("1", accountId: "a", type: "Mailbox")
        #expect(try await !sync.serverChanged())

        try store.setSyncState("0", accountId: "a", type: "Email")
        #expect(try await sync.serverChanged())

        try store.setSyncState("1", accountId: "a", type: "Email")
        try store.setSyncState("0", accountId: "a", type: "Mailbox")
        #expect(try await sync.serverChanged())
    }
}

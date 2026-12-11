import Foundation

/// The settings kept by sidebar key, cleared for a deleted mailbox. SQLite gives a new smart mailbox the
/// id of the last one deleted, so a deleted one's settings go with it, and a new one starts with none
/// left behind (a copy took the color of a mailbox deleted earlier).
@MainActor
enum MailboxSettings {
    static let didForget = Notification.Name("MailboxSettingsDidForget")
    /// `didForget`'s sidebar key: the mailbox forgotten, with the submailboxes made inside it.
    nonisolated static let forgottenKey = "key"

    /// By key: color, symbol, displayed count and whether it counts submailboxes, columns, Submailboxes tab.
    private static let byKey = [
        MailboxColors.defaultsKey, MailboxSymbols.defaultsKey, DisplayedCounts.kindsKey, DisplayedCounts.includesKey,
        ListColumns.mailboxesKey, SubmailboxSettings.defaultsKey,
    ]
    /// Lists of keys: color in the message list, the sidebar's order and its open rows.
    private static let lists = [
        MailboxColors.listDefaultsKey, SidebarViewController.orderDefaultsKey, SidebarViewController.expandedDefaultsKey,
    ]

    /// Forgets smart mailbox `id`'s settings, and those of the submailboxes made inside it.
    static func forgetSmartMailbox(_ id: Int64) { forget("smart.\(id)") }

    /// Forgets the settings of the mailbox with this sidebar key, and those of the submailboxes made inside it.
    static func forget(_ key: String) {
        func isIt(_ other: String) -> Bool { other == key || other.hasPrefix(key + ".") }
        let defaults = UserDefaults.standard
        var forgot = false
        for name in byKey {
            guard let all = defaults.dictionary(forKey: name), all.keys.contains(where: isIt) else { continue }
            defaults.set(all.filter { !isIt($0.key) }, forKey: name)
            forgot = true
        }
        for name in lists {
            guard let all = defaults.stringArray(forKey: name), all.contains(where: isIt) else { continue }
            defaults.set(all.filter { !isIt($0) }, forKey: name)
            forgot = true
        }
        if forgot {
            MailboxColors.invalidateCache()
            MailboxSymbols.invalidateCache()
            NotificationCenter.default.post(name: didForget, object: nil, userInfo: [forgottenKey: key])
        }
    }
}

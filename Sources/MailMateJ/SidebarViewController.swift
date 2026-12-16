import AppKit
import GmailKit
import MailStore
import MailSync

final class SidebarNode: NSObject {
    enum Kind { case header, unified, account, mailbox, smart }

    let key: String
    let kind: Kind
    var title: String
    /// The SF Symbol shown before the title; none ("") for the submailboxes a Submailboxes tab makes,
    /// as in MailMate (one chosen with the Symbol menu still shows).
    let symbol: String
    var scope: MessageScope?
    let accountId: String?
    /// JMAP role of a mailbox node ("inbox", "sent", ...).
    var role: String?
    var badge = 0
    var warning: String?
    /// The account is offline: its row in red, " (offline)" after its name, as in MailMate.
    var isOffline = false
    /// Why, or what's waiting for it (the row's tooltip).
    var offlineReason: String?
    var info: String?
    var isBusy = false
    /// Its badge is a mailbox's own count (kept by the server, and here as changes are made), not one
    /// queried from the messages: fresh with every rebuild, also one that keeps the queried counts.
    var countedFromMailboxes = false
    /// Made by a Submailboxes tab (one per value, account or source of the mailbox above), so it comes
    /// and goes with the mail: nothing can be made inside it.
    var isGenerated = false
    var children: [SidebarNode] = []

    init(key: String, kind: Kind, title: String, symbol: String = "", scope: MessageScope? = nil, accountId: String? = nil) {
        self.key = key
        self.kind = kind
        self.title = title
        self.symbol = symbol
        self.scope = scope
        self.accountId = accountId
    }

    /// This row and the rows inside it, as new nodes (for another outline: the mailbox editor's sidebar).
    func copied() -> SidebarNode {
        let node = SidebarNode(key: key, kind: kind, title: title, symbol: symbol, scope: scope, accountId: accountId)
        node.role = role
        node.badge = badge
        node.warning = warning
        node.isOffline = isOffline
        node.offlineReason = offlineReason
        node.info = info
        node.isBusy = isBusy
        node.isGenerated = isGenerated
        node.children = children.map { $0.copied() }
        return node
    }
}

/// Source-list sidebar: unified "Mailboxes" by role, then "Sources" with each account's folder tree.
@MainActor
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate,
    NSTextFieldDelegate
{
    var onSelect: ((SidebarNode) -> Void)?
    /// The selected mailbox went away (deleted): nothing is selected, as in MailMate.
    var onSelectNone: (() -> Void)?
    /// A mailbox or account was renamed in its row.
    var onRename: ((SidebarNode) -> Void)?
    /// Edit an account's settings (a double-click on it, or Edit Account… in its menu).
    var onEditAccount: ((String) -> Void)?
    /// Unread counts, activity spinners, sync warnings and status tooltips on the rows; MailMate's
    /// mailbox editor shows its sidebar without any of them.
    var showsStatus = true
    /// The first viewer window's sidebar. It builds the tree with every change (reloading with each store
    /// change) and posts `treeDidChange`; the other viewers' sidebars, the mailbox editor's, the menus and
    /// the mailbox picker take the tree from it, so the mail is queried once per change.
    static weak var main: SidebarViewController?

    /// Takes over as `main` (its viewer window was closed): counts the tree from now on.
    func becomeMain() {
        Self.main = self
        saveOnQuit()
        reloadInBackground()
    }

    private var savesOnQuit = false
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []

    private func saveOnQuit() {
        guard !savesOnQuit else { return }
        savesOnQuit = true
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.saveForNextLaunch(now: true) }
        })
    }

    /// Opens a mailbox in another viewer window: a new tab (true) or window (false). Set in viewer windows.
    var onOpenInViewer: ((SidebarNode, Bool) -> Void)?
    static let treeDidChange = Notification.Name("SidebarTreeDidChange")

    /// The main sidebar's tree as it is now (to read: for menus and lists), else one built without counts.
    static func currentTree(model: AppModel) -> [SidebarNode] {
        main?.roots ?? buildTree(store: model.store, counts: false, hiding: model.deletingMailboxes)
    }

    private let model: AppModel
    private let outline = SidebarOutlineView()
    /// What Tab focuses for the sidebar.
    var keyView: NSView { outline }
    /// Sections (Mailboxes, Sources) the user hid with the header's Hide, remembered across launches (as
    /// the last sidebar to change them left them).
    private var hiddenSections = Set(UserDefaults.standard.stringArray(forKey: "SidebarHiddenSections") ?? [])
    private var roots: [SidebarNode] = []
    private var expandedKeys: Set<String>
    private var suppressSelection = false
    /// Set while `reload()` re-expands rows, so expansion callbacks don't refresh statuses per row.
    private var isReloading = false
    static let expandedDefaultsKey = "SidebarExpandedKeys"
    /// A row opened or closed by the user in one sidebar (the object), for its partner to follow:
    /// "key" and "expanded".
    static let expansionDidChange = Notification.Name("SidebarExpansionDidChange")
    /// Set while following another sidebar's row, so it isn't passed back.
    private var following = false
    /// The sidebar whose rows this one opens and closes with, and the other way round: the mailbox
    /// editor's and the viewer it was opened from. Viewer windows and tabs keep their own rows open.
    weak var expansionPartner: SidebarViewController?

    /// Opens and closes the rows (and sections) as another sidebar has them: a new tab or window starts
    /// as the one it was opened from, the mailbox editor as the viewer it was opened from.
    func takeExpansion(from other: SidebarViewController) {
        expandedKeys = other.expandedKeys
        hiddenSections = other.hiddenSections
        guard isViewLoaded else { return }  // the first reload opens them
        following = true
        defer { following = false }
        // A row holding the selection stays open, so it doesn't lose the mailbox it shows.
        let holding = Set(selectedNode.map { ancestors(of: $0).map(ObjectIdentifier.init) } ?? [])
        func apply(_ nodes: [SidebarNode]) {
            for node in nodes where !node.children.isEmpty {
                if expandedKeys.contains(node.key) {
                    outline.expandItem(node)
                    apply(node.children)
                } else if outline.isItemExpanded(node), !holding.contains(ObjectIdentifier(node)) {
                    outline.collapseItem(node)
                }
            }
        }
        for root in roots {
            if root.kind == .header {
                if hiddenSections.contains(root.key) { outline.collapseItem(root) } else { outline.expandItem(root) }
                let row = outline.row(forItem: root)
                if row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarHeaderCell {
                    cell.isHidingSection = hiddenSections.contains(root.key)
                }
            }
            apply(root.children)
        }
    }

    init(model: AppModel) {
        self.model = model
        expandedKeys = Set(UserDefaults.standard.stringArray(forKey: Self.expandedDefaultsKey) ?? [])
        super.init(nibName: nil, bundle: nil)
        // Posted on the main thread; at once, before the sidebar shows the new mailbox. Each sidebar keeps
        // its own rows open, so the forgotten mailbox's are taken out of each.
        observers.append(NotificationCenter.default.addObserver(forName: MailboxSettings.didForget, object: nil, queue: nil) { [weak self] note in
            guard let key = note.userInfo?[MailboxSettings.forgottenKey] as? String else { return }
            MainActor.assumeIsolated {
                self?.expandedKeys = self?.expandedKeys.filter { $0 != key && !$0.hasPrefix(key + ".") } ?? []
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .submailboxSettingsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        })
        observers.append(NotificationCenter.default.addObserver(forName: MailboxColors.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.restyleVisibleRows() }
        })
        // The names stay solid whatever the window's focus: they're drawn in a color of their own, not
        // blended with the sidebar (see SidebarCellText), so nothing is set again when it changes.
        observers.append(NotificationCenter.default.addObserver(forName: Self.expansionDidChange, object: nil, queue: nil) { [weak self] note in
            guard let key = note.userInfo?["key"] as? String, let expanded = note.userInfo?["expanded"] as? Bool else { return }
            let sender = (note.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, let partner = self.expansionPartner, sender == ObjectIdentifier(partner) else { return }
                self.follow(key, expanded: expanded)
            }
        })
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// The partner's row opened or closed by the user: this one's too, so a viewer's sidebar and the
    /// mailbox editor's keep the same rows open. A row holding this sidebar's selection stays open, so it
    /// doesn't lose the mailbox it shows.
    private func follow(_ key: String, expanded: Bool) {
        if expanded { expandedKeys.insert(key) } else { expandedKeys.remove(key) }
        guard isViewLoaded, let node = find(key, in: roots), outline.isItemExpanded(node) != expanded else { return }
        following = true
        defer { following = false }
        if expanded {
            outline.expandItem(node)
            expandRemembered(node.children)
        } else if !(selectedNode.map { ancestors(of: $0).contains { $0 === node } } ?? false) {
            outline.collapseItem(node)
        }
    }

    /// Shows changed mailbox colors without rebuilding the tree.
    private func restyleVisibleRows() {
        let rows = outline.rows(in: outline.visibleRect)
        guard rows.length > 0 else { return }
        for row in rows.location..<(rows.location + rows.length) {
            guard let node = outline.item(atRow: row) as? SidebarNode,
                let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell
            else { continue }
            cell.configure(node, plain: isInEditor)
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("main"))
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.floatsGroupRows = false
        outline.rowSizeStyle = .custom
        outline.rowHeight = 23  // MailMate density (the source-list default is 28).
        outline.dataSource = self
        outline.delegate = self
        outline.autoresizesOutlineColumn = false

        let menu = NSMenu()
        menu.delegate = self
        outline.menu = menu
        outline.target = self
        outline.doubleAction = #selector(rowDoubleClicked(_:))
        outline.registerForDraggedTypes([Self.dragType])
        outline.setDraggingSourceOperationMask(.move, forLocal: true)
        outline.draggingDestinationFeedbackStyle = .sourceList
        outline.onReturn = { [weak self] in
            guard let self, let node = selectedNode, canRename(node) else { return NSSound.beep() }
            beginRename(key: node.key, thenEdit: false)
        }

        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let container = NSView()
        for v in [scroll, progressBar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        progressBar.isHidden = !showsStatus
        progressHeight = progressBar.heightAnchor.constraint(equalToConstant: showsStatus ? SyncProgressBar.height : 0)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: progressBar.topAnchor),
            progressBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            progressBar.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            progressHeight,
        ])
        view = container
    }

    /// Sync and download progress at the bottom (the main window's sidebar), there all the time, empty
    /// while nothing is under way, as MailMate's storage bar is: the rows above never move or hide for it.
    private let progressBar = SyncProgressBar()
    private var progressHeight: NSLayoutConstraint!

    /// Shows `fraction` done on the progress bar, with the first of `texts` that fits across it, or empties it.
    func showProgress(_ shown: Bool, fraction: Double = 0, texts: [String] = []) {
        guard shown else { return progressBar.empty() }
        progressBar.fraction = fraction
        progressBar.texts = texts
    }

    var selectedNode: SidebarNode? { outline.item(atRow: outline.selectedRow) as? SidebarNode }

    /// Updates activity spinners, warnings and tooltips of visible rows in place (no reload, so
    /// spinners keep animating). Spinners stay where the work is: a row spins when its account syncs
    /// or downloads, when the download is working on its mailbox, for unified mailboxes when any
    /// mailbox with that role is busy, for collapsed rows when anything inside them is busy, and for a
    /// smart mailbox whose mailbox list names a busy account or mailbox itself (not through All
    /// Messages or a unified mailbox, which would set nearly every smart mailbox spinning); of its
    /// submailboxes, only the busy account's.
    func refreshStatuses() {
        guard showsStatus else { return }
        let busyIDs = model.busyMailboxIDs
        var busyRoles = Set<String>()
        var mailboxAccounts: [Int64: String] = [:]

        func selfBusy(_ node: SidebarNode) -> Bool {
            switch node.kind {
            case .account: return node.accountId.map(model.isBusy) ?? false
            case .mailbox:
                if case .mailbox(let id)? = node.scope?.base {
                    if let accountId = node.accountId { mailboxAccounts[id] = accountId }
                    return busyIDs.contains(id)
                }
                return false
            default: return false
            }
        }
        /// Updates `node` and its subtree; returns whether anything in the subtree is busy.
        @discardableResult
        func update(_ node: SidebarNode) -> Bool {
            let own = selfBusy(node)
            if own, let role = node.role { busyRoles.insert(role) }
            let inside = node.children.map(update).contains(true)
            if node.kind == .account, let id = node.accountId {
                node.warning = model.syncWarning(accountId: id)
                node.isOffline = model.isOffline(accountId: id)
                node.offlineReason = model.offlineReason(accountId: id)
                node.info = model.downloadInfo(accountId: id)
            }
            node.isBusy = own || (inside && !outline.isItemExpanded(node))
            return own || inside
        }
        for root in roots where root.key != "header.mailboxes" { root.children.forEach { update($0) } }

        guard let unified = roots.first(where: { $0.key == "header.mailboxes" }) else { return reconfigureVisibleRows() }
        // Smart mailboxes: by the busy accounts whose mail their Mailboxes tab brings in by name (an
        // account, one of its mailboxes being downloaded, or another smart mailbox), Any/All/None followed.
        // Uses the in-memory catalog and the mailbox->account map built above (zero SQLite per status tick).
        let smart = Dictionary(model.store.cachedSmartMailboxes().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        /// nil: the smart mailbox names no account (it lists Inbox, say).
        var busyBySmart: [Int64: Set<String>?] = [:]
        func busyAccounts(_ id: Int64, visited: Set<Int64> = []) -> Set<String>? {
            if let known = busyBySmart[id] { return known }
            guard !visited.contains(id), let record = smart[id] else { return nil }
            let accounts = record.definition.sources.namedAccounts { key -> Set<String>? in
                switch MessageScope(key: key)?.base {
                case .account(let account)?, .allInAccount(let account)?, .flaggedInAccount(let account)?:
                    return model.isBusy(accountId: account) ? [account] : []
                case .mailbox(let box)?, .flaggedInMailbox(let box)?:
                    // While its account syncs or downloads (mail arriving in it), or it's downloading itself.
                    guard let account = mailboxAccounts[box] else { return [] }
                    return model.isBusy(accountId: account) || busyIDs.contains(box) ? [account] : []
                case let scope? where scope.smartID != nil:
                    return busyAccounts(scope.smartID!, visited: visited.union([id]))
                default:
                    return nil  // names no account (Inbox, All Messages)
                }
            }
            busyBySmart[id] = .some(accounts)
            return accounts
        }
        @discardableResult
        func mark(_ node: SidebarNode) -> Bool {
            let own: Bool
            switch node.scope?.base {
            case .role(let role)?: own = busyRoles.contains(role)
            case .allMessages?: own = !busyIDs.isEmpty
            // A smart mailbox's per-account submailbox: when the smart mailbox brings in that busy account;
            // a per-value one never (its smart mailbox shows it, not dozens of children at once).
            case .smartAccount(let id, let account)?, .smartAccountValue(let id, let account, _, _)?:
                own = busyAccounts(id)?.contains(account) ?? false
            case .smartValue?, .value?: own = false
            case let scope? where scope.smartID != nil: own = !(busyAccounts(scope.smartID!) ?? []).isEmpty
            default: own = selfBusy(node)  // a special mailbox's submailbox (Inbox ▸ Alice): its mailbox
            }
            let inside = node.children.map(mark).contains(true)
            node.isBusy = own || (inside && !outline.isItemExpanded(node))
            return own || inside
        }
        unified.children.forEach { mark($0) }
        reconfigureVisibleRows()
    }

    /// Every row's key, in tree order: equal when the rows are the same.
    private static func keys(_ nodes: [SidebarNode]) -> [String] {
        nodes.flatMap { [$0.key] + keys($0.children) }
    }

    private func reconfigureVisibleRows() {
        #if DEBUG
            let started = MonotonicClock.now
            defer {
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_STATUS_TIMING"] != nil {
                    NSLog("MMJ visible rows configured in \(started.duration(to: .now))")
                }
            }
        #endif
        let rows = outline.rows(in: outline.visibleRect)
        for row in rows.location..<(rows.location + rows.length) {
            guard let node = outline.item(atRow: row) as? SidebarNode, node.kind != .header,
                let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell
            else { continue }
            cell.configure(node, plain: !showsStatus)
        }
    }

    /// Rebuilds the tree from the store, keeping expansion and selection. With `keepingCounts` (only the
    /// mailbox list changed: a new smart mailbox), the rows already here keep their counts and generated
    /// submailboxes, so only new rows are queried.
    func reload(keepingCounts: Bool = false) { reload(keepingCounts: keepingCounts, reusing: nil) }

    /// `reload`, reusing `saved` rows (those of the last launch) as `keepingCounts` reuses the rows shown.
    private func reload(keepingCounts: Bool, reusing saved: [String: SidebarNode]?) {
        if !keepingCounts, saved == nil {
            builtGeneration += 1  // a tree being built in the background has older counts
            // Counted now, changes made so far included.
            buildSerial += 1
            appliedSerial = buildSerial
            adjustments = []
        }
        var reuse = saved
        if keepingCounts {
            var old: [String: SidebarNode] = [:]
            func index(_ nodes: [SidebarNode]) { for n in nodes { old[n.key] = n; index(n.children) } }
            index(roots)
            reuse = old
        }
        // Other sidebars (other viewers', the editor's) mirror the main one, which was just built (or will
        // post `treeDidChange`).
        let fresh = if let main = Self.main, main !== self {
            main.roots.map { $0.copied() }
        } else {
            Self.buildTree(store: model.store, counts: showsStatus, reuse: reuse, hiding: model.deletingMailboxes)
        }
        apply(fresh)
    }

    /// After a change made here (a count chosen, a smart mailbox added, submailboxes changed): the rows at
    /// once, keeping the counts shown, and everything counted again off the main thread, so the click
    /// doesn't wait for dozens of queries (`reload()` counts them all where it's called).
    func rebuild() {
        reload(keepingCounts: true)
        reloadInBackground()
    }

    /// Smart mailboxes' counts, kept from build to build (the main sidebar's background builds).
    private lazy var smartCounter: SmartCounter? = try? SmartCounter(store: model.store)
    /// Bumped by each reload that counts: a tree built in the background shows only if none came after it started.
    private var builtGeneration = 0
    private var isBuilding = false
    private var buildAgain = false
    /// After a tree built in the background was put in place (rows' scopes may have changed).
    var onRebuilt: (() -> Void)?

    /// `reload()` for a store change: the tree and its counts (dozens of queries, more with more mail)
    /// are built off the main thread, so actions and selections don't wait for them; the rows are
    /// updated when it's done. One build at a time: changes meanwhile make one more after it.
    func reloadInBackground() {
        // Non-main viewer sidebars follow `Self.main` via `treeDidChange` once its background build finishes.
        if let main = Self.main, main !== self { return }
        guard Self.main === self, showsStatus else { return reload() }
        if isBuilding {
            buildAgain = true
            return
        }
        isBuilding = true
        let generation = builtGeneration
        buildSerial += 1
        let serial = buildSerial
        let store = model.store
        let hiding = model.deletingMailboxes
        Task {
            let counter = smartCounter
            let built = await Task.detached(priority: .userInitiated) {
                BuiltTree(roots: Self.buildTree(store: store, counter: counter, hiding: hiding))
            }.value
            isBuilding = false
            // Built from before a change that came meanwhile: its counts are still newer than the rows',
            // but rows it has or lacks (a mailbox deleted since) wait for the build that follows.
            if generation == builtGeneration, !buildAgain || Self.keys(built.roots) == Self.keys(roots) {
                // Nor do its mailboxes' own counts, which an action since may have changed here already.
                if buildAgain { Self.keepMailboxCounts(of: roots, in: built.roots) }
                // Unread counts moved since it started: in it too (those from before it, it counted).
                adjustments.removeAll { $0.serial < serial }
                for adjustment in adjustments { Self.adjust(built.roots, by: adjustment.changes) }
                appliedSerial = serial
                builtGeneration += 1
                apply(built.roots)
                onRebuilt?()
                saveForNextLaunch()
            }
            if buildAgain {
                buildAgain = false
                reloadInBackground()
            }
        }
    }

    /// Each background build's number (`buildSerial`, the last one started) and the last put in place.
    private var buildSerial = 0
    private var appliedSerial = 0
    /// Unread counts `adjustUnread` moved (row key → by how much), each with the last build started
    /// before its change: builds started before it don't have it, so they get it too.
    private var adjustments: [(serial: Int, changes: [String: Int])] = []

    /// Messages just turned read (`change` -1) or unread (1). Rows counting unread mail with a query
    /// (smart mailboxes and their submailboxes, All Messages, ...) move by how many of them they show,
    /// found off the main thread in milliseconds, rather than with the next count of everything (which
    /// follows, and puts right any it couldn't work out: those picking messages by being read).
    func adjustUnread(of ids: [Int64], by change: Int) {
        // Another viewer's sidebar: the main one counts, and this one follows it (`treeDidChange`).
        if let main = Self.main, main !== self { return main.adjustUnread(of: ids, by: change) }
        guard Self.main === self, showsStatus, !ids.isEmpty, ids.count <= 500 else { return }
        let serial = buildSerial  // before the change: builds from now on count it
        let usual = DisplayedCounts.countingUnread(roots)
        var rows: [(key: String, scope: MessageScope)] = []
        func collect(_ nodes: [SidebarNode]) {
            for n in nodes {
                if !n.countedFromMailboxes, let scope = n.scope, usual.contains(n.key) { rows.append((n.key, scope)) }
                collect(n.children)
            }
        }
        collect(roots)
        guard !rows.isEmpty else { return }
        let (store, scopes) = (model.store, rows.map(\.scope))
        Task {
            let counts = await Task.detached(priority: .userInitiated) { try? store.counts(of: ids, in: scopes) }.value
            // Gone when a count of everything that has the change already shows.
            guard let counts, appliedSerial <= serial else { return }
            var changes: [String: Int] = [:]
            for (row, count) in zip(rows, counts) {
                if let count, count > 0 { changes[row.key] = change * count }
            }
            guard !changes.isEmpty else { return }
            adjustments.append((serial, changes))
            Self.adjust(roots, by: changes)
            reconfigureVisibleRows()
            NotificationCenter.default.post(name: Self.treeDidChange, object: self)  // for the other viewers
        }
    }

    private static func adjust(_ nodes: [SidebarNode], by changes: [String: Int]) {
        for n in nodes {
            if let change = changes[n.key] { n.badge = max(0, n.badge + change) }
            adjust(n.children, by: changes)
        }
    }

    /// Gives `fresh`'s rows the mailbox counts (see `countedFromMailboxes`) the same rows have in `current`.
    private static func keepMailboxCounts(of current: [SidebarNode], in fresh: [SidebarNode]) {
        var counts: [String: Int] = [:]
        func index(_ nodes: [SidebarNode]) {
            for n in nodes {
                if n.countedFromMailboxes { counts[n.key] = n.badge }
                index(n.children)
            }
        }
        index(current)
        func update(_ nodes: [SidebarNode]) {
            for n in nodes {
                if n.countedFromMailboxes, let count = counts[n.key] { n.badge = count }
                update(n.children)
            }
        }
        update(fresh)
    }

    /// Nodes made off the main thread, handed to it once (nothing else holds them).
    private struct BuiltTree: @unchecked Sendable { let roots: [SidebarNode] }

    /// Puts a freshly built tree in place: counts updated in the rows as they are when the rows are the
    /// same, else the outline reloaded, keeping expansion and selection.
    private func apply(_ fresh: [SidebarNode]) {
        defer { if Self.main === self { NotificationCenter.default.post(name: Self.treeDidChange, object: self) } }
        var freshScopes: [String: MessageScope] = [:]
        var freshParents: [String: String] = [:]
        func record(_ nodes: [SidebarNode], parent: String?) {
            for n in nodes {
                if let scope = n.scope { freshScopes[n.key] = scope }
                if let parent { freshParents[n.key] = parent }
                record(n.children, parent: n.key)
            }
        }
        record(fresh, parent: nil)
        MailboxColors.scopes = freshScopes
        MailboxColors.parents = freshParents
        // Usually only counts and states changed: update the rows in place, so nothing is reloaded or
        // re-expanded (which made expanding a row stutter while mail synced). Rebuild when rows come or go.
        if Self.keys(fresh) == Self.keys(roots) {
            var old: [String: SidebarNode] = [:]
            func index(_ nodes: [SidebarNode]) { for n in nodes { old[n.key] = n; index(n.children) } }
            index(roots)
            func update(_ nodes: [SidebarNode]) {
                for n in nodes {
                    if let node = old[n.key] {
                        node.badge = n.badge
                        node.countedFromMailboxes = n.countedFromMailboxes
                        node.warning = n.warning
                        node.isOffline = n.isOffline
                        node.offlineReason = n.offlineReason
                        node.info = n.info
                        node.role = n.role
                        node.title = n.title
                        node.scope = n.scope  // a special mailbox's conditions wrap its submailboxes
                    }
                    update(n.children)
                }
            }
            update(fresh)
            refreshStatuses()
            return
        }
        // Rows came or went: rebuilt, the outline would drop a name being typed. Once it's done.
        if renaming != nil {
            reloadAfterRename = true
            return
        }
        let previous = selectedNode?.key
        // At launch, the mailbox chosen last time (the main window's sidebar), else Inbox.
        let launchKey = startKey ?? (remembersSelection ? UserDefaults.standard.string(forKey: Self.lastMailboxDefaultsKey) : nil)
        var selectedKey = previous ?? launchKey ?? "unified.inbox"
        // A mailbox made here a moment ago has a new key once its server made it: the same row.
        if let previous, previous.contains(MailStore.pendingMailboxPrefix), find(previous, in: fresh) == nil,
            case .mailbox(let id)? = selectedNode?.scope, let made = Self.node(scope: .mailbox(id), in: fresh)
        {
            selectedKey = made.key
        }
        let topRow = firstVisibleRow()
        roots = fresh
        isReloading = true
        defer { isReloading = false }
        suppressSelection = true
        outline.reloadData()
        for root in roots where !hiddenSections.contains(root.key) {
            outline.expandItem(root)
            expandRemembered(root.children)
        }
        // The reload collapsed every row a moment, which scrolled to the top: back to the rows shown.
        if let topRow { scroll(backTo: topRow) }
        // The last mailbox (or Inbox) at launch; after the selected mailbox is deleted, nothing (as MailMate does).
        if let node = find(selectedKey, in: roots) ?? (previous == nil ? find("unified.inbox", in: roots) : nil) {
            var row = outline.row(forItem: node)
            if row < 0 {  // inside a collapsed row: open its ancestors
                reveal(node)
                row = outline.row(forItem: node)
            }
            if row >= 0 {
                outline.selectRowIndexes([row], byExtendingSelection: false)
                if previous == nil {  // at launch, show where it is (once the rows above it are in)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, let selected = selectedNode else { return }
                        let row = outline.row(forItem: selected)
                        if row >= 0 { outline.scrollRowToVisible(row) }
                    }
                }
            }
        } else {
            outline.deselectAll(nil)
        }
        suppressSelection = false
        if previous != nil, selectedNode == nil { onSelectNone?() }
        refreshStatuses()
    }

    /// The topmost row in view (under the toolbar), how far it starts from the scrolled-to top, and that top.
    private struct TopRow { let key: String; let offset: CGFloat; let origin: NSPoint }

    private func firstVisibleRow() -> TopRow? {
        guard let clip = outline.enclosingScrollView?.contentView, outline.numberOfRows > 0 else { return nil }
        let visible = outline.convert(clip.bounds, from: clip)
        let rows = outline.rows(in: visible)
        let first = (rows.location..<(rows.location + rows.length)).first {
            outline.rect(ofRow: $0).minY >= visible.minY + clip.contentInsets.top
        }
        guard let first, let node = outline.item(atRow: first) as? SidebarNode else { return nil }
        return TopRow(key: node.key, offset: outline.rect(ofRow: first).minY - visible.minY, origin: clip.bounds.origin)
    }

    /// Scrolls so `top`'s row is where it was; gone, to where the rows were scrolled.
    private func scroll(backTo top: TopRow) {
        guard let scrollView = outline.enclosingScrollView else { return }
        let clip = scrollView.contentView
        var bounds = clip.bounds
        bounds.origin = top.origin
        if let node = find(top.key, in: roots), case let row = outline.row(forItem: node), row >= 0 {
            bounds.origin.y = outline.convert(outline.rect(ofRow: row), to: clip).minY - top.offset
        }
        let origin = clip.constrainBoundsRect(bounds).origin
        #if DEBUG
            if ProcessInfo.processInfo.environment["MMJ_DEBUG_SIDEBAR_SCROLL"] != nil {
                NSLog("MMJ sidebar reload: top row \(top.key) at \(top.offset), scrolled \(top.origin.y) → \(origin.y) (the reload left \(clip.bounds.minY))")
            }
        #endif
        guard origin != clip.bounds.origin else { return }
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
    }

    #if DEBUG
        /// Shows the first header as hovered (Hide visible); with `toggle`, hides its section too.
        func debugHeader(toggle: Bool) {
            guard let header = roots.first, let cell = outline.view(atColumn: 0, row: outline.row(forItem: header), makeIfNecessary: false) as? SidebarHeaderCell
            else { return NSLog("MMJ header: none") }
            cell.mouseEntered(with: NSEvent())
            if toggle { toggleSection(header) }
            NSLog("MMJ header: rows \(outline.numberOfRows), expanded \(outline.isItemExpanded(header)), hidden \(hiddenSections)")
        }

        func debugFocus() { view.window?.makeFirstResponder(outline) }

        /// Logs each header's row frame and its neighbours'.
        func debugRowFrames() {
            for root in roots {
                let row = outline.row(forItem: root)
                guard row >= 0 else { continue }
                let frames = (max(0, row - 1)...min(outline.numberOfRows - 1, row + 1)).map { NSStringFromRect(outline.rect(ofRow: $0)) }
                NSLog("MMJ rows around \(root.title) (row \(row)): \(frames) intercell \(outline.intercellSpacing)")
            }
        }

        /// Selects the item with `key` as a click would (fires `onSelect`).
        func debugExpand(key: String) {
            if let node = find(key, in: roots) { outline.expandItem(node) }
        }

        /// Opens or closes a row, as a click on its triangle does.
        func debugToggle(key: String) {
            guard let node = find(key, in: roots) else { return NSLog("MMJ toggle: no row \(key)") }
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
        }

        /// The rows open (with something inside), by key.
        var debugOpenRows: String {
            (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? SidebarNode }
                .filter { $0.kind != .header && !$0.children.isEmpty && outline.isItemExpanded($0) }.map(\.key).joined(separator: " ")
        }

        /// The rows with something inside, by key.
        var debugFolders: String {
            (0..<outline.numberOfRows).compactMap { outline.item(atRow: $0) as? SidebarNode }
                .filter { $0.kind != .header && !$0.children.isEmpty }.map(\.key).joined(separator: " ")
        }

        /// Chooses a Displayed Count for `key` ("inherit" for none) as its menu does, logging how long the
        /// main thread took and the row's badge 80 ms and 1 s after; with `full`, a whole reload's time first.
        func debugChooseCount(key: String, kind: String, full: Bool) async {
            if full {
                let start = MonotonicClock.now
                reload()
                NSLog("MMJ count choice: a full reload takes \(start.duration(to: .now))")
            }
            let start = MonotonicClock.now
            DisplayedCounts.set(DisplayedCounts.Kind(rawValue: kind), for: key)
            rebuild()
            NSLog("MMJ count choice \(key)=\(kind): main thread \(start.duration(to: .now)), badge \(find(key, in: roots)?.badge ?? -1)")
            try? await Task.mmjSleep(for: .milliseconds(80))
            NSLog("MMJ count choice \(key)=\(kind): badge 80 ms after \(find(key, in: roots)?.badge ?? -1)")
            try? await Task.mmjSleep(for: .seconds(1))
            NSLog("MMJ count choice \(key)=\(kind): badge settled \(find(key, in: roots)?.badge ?? -1)")
        }

        var debugInboxBadge: Int { find("unified.inbox", in: roots)?.badge ?? -1 }
        /// Every row's badge, as "key=count", in tree order (MMJ_DEBUG_BADGES).
        var debugBadges: String {
            func walk(_ nodes: [SidebarNode]) -> [String] { nodes.flatMap { ["\($0.key)=\($0.badge)"] + walk($0.children) } }
            return walk(roots).joined(separator: " ")
        }

        /// Moves rows as drops would: "key>targetKey@index", several separated by ";".
        func debugMove(_ spec: String) {
            for step in spec.split(separator: ";") {
                let parts = step.split(separator: ">").map(String.init)
                guard parts.count == 2 else { continue }
                let target = parts[1].split(separator: "@").map(String.init)
                guard let node = find(parts[0], in: roots), let into = find(target[0], in: roots) else { continue }
                move(node, into: into, at: Int(target.count > 1 ? target[1] : "-1") ?? -1)
                reload()
            }
            NSLog("MMJ sidebar order: \(roots.map { "\($0.title): " + $0.children.map(\.title).joined(separator: ", ") }.joined(separator: " | "))")
        }

        func debugSelect(key: String) { select(key: key) }
        func debugNode(key: String) -> SidebarNode? { find(key, in: roots) }
        func debugBadge(key: String) -> Int { find(key, in: roots)?.badge ?? -1 }

        /// The Mailboxes section's rows, top level, in order.
        var debugOrder: String { roots.first?.children.map(\.title).joined(separator: ", ") ?? "" }

        /// Logs a mailbox's message items (title, enabled); `choose` ("erase", "read") does one as its
        /// menu item does (Erase confirmed).
        /// A mailbox's context menu: titles, "-" between groups, "(off)" when greyed out.
        func debugContextMenu(key: String) -> [String] {
            guard let node = find(key, in: roots) else { return ["no \(key)"] }
            let menu = NSMenu()
            fillContextMenu(menu, for: node)
            return menu.items.map { $0.isSeparatorItem ? "-" : $0.title + ($0.isEnabled && ($0.action != nil || $0.submenu != nil) ? "" : " (off)") }
        }

        func debugEmpty(key: String, choose: String?) {
            guard let node = find(key, in: roots) else { return NSLog("MMJ empty: no \(key)") }
            let items = messageItems(node)
            NSLog("MMJ empty: \(key) items=\(items.map { "\($0.title)\($0.action == nil ? " (off)" : "")" })")
            guard let scope = node.scope else { return }
            if choose == "erase", items.contains(where: { $0.title.hasPrefix("Empty") && $0.action != nil }) { model.emptyMailbox(scope) }
            if choose == "read" { model.markAllRead(scope) }
        }

        /// Renames `key` to `name` as typed, refreshing the rows meanwhile as a download does (and, with
        /// `rebuild`, adding a smart mailbox, which rebuilds them), then Return; logs what the field showed.
        func debugRenameWhileRefreshing(key: String, name: String, rebuild: Bool) {
            NSApp.activate(ignoringOtherApps: true)
            view.window?.makeKeyAndOrderFront(nil)
            beginRename(key: key, thenEdit: false)
            guard let node = find(key, in: roots), case let row = outline.row(forItem: node), row >= 0,
                let editor = (outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell)?.textField?.currentEditor()
                    as? NSTextView
            else { return NSLog("MMJ rename: not editing") }
            editor.insertText(name, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            for _ in 0..<3 {
                refreshStatuses()
                reconfigureVisibleRows()
                reload()
            }
            let added = rebuild ? try? model.store.createSmartMailbox(name: "Rebuild", parentId: nil) : nil
            if added != nil { reload() }
            NSLog("MMJ rename: field shows \"\(editor.string)\" after refreshes, still editing \(renaming != nil)")
            editor.insertNewline(nil)
            NSLog("MMJ rename: kept \"\(find(key, in: roots)?.title ?? "-")\", rows rebuilt \(added.map { find("smart.\($0)", in: roots) != nil } ?? false)")
            if let added { model.deleteSmartMailbox(id: added) }
        }

        /// The first visible rows' title colors, as drawn and as resolved, with each cell's background style.
        var debugTitleColors: String {
            let rows = outline.rows(in: outline.visibleRect)
            return (rows.location..<(rows.location + min(rows.length, 8))).compactMap { row -> String? in
                (outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell)?.debugTitle
            }.joined(separator: "; ")
        }

        func debugRefreshStatuses() { refreshStatuses() }
        func debugScrollToTop() { outline.scrollRowToVisible(0) }

        /// Shows `key`'s row offline (or busy) or not, as the model would, without changing it.
        func debugShow(key: String, offline: Bool? = nil, busy: Bool? = nil) {
            guard let node = find(key, in: roots), case let row = outline.row(forItem: node), row >= 0 else { return }
            if let offline {
                node.isOffline = offline
                node.offlineReason = offline ? "Taken offline (debug)" : nil
            }
            if let busy { node.isBusy = busy }
            (outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell)?.configure(node, plain: !showsStatus)
        }

        /// The row's views, for the spinner coming and going.
        func debugCellViews(key: String) -> String {
            guard let node = find(key, in: roots), case let row = outline.row(forItem: node), row >= 0,
                let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false)
            else { return "-" }
            return cell.subviews.map { "\(Swift.type(of: $0))\($0.isHidden ? " hidden" : "")" }.joined(separator: ", ")
        }

        /// A dragged row's image as AppKit makes it from the cell's parts, written to `path`.
        func debugDragImage(key: String, to path: String) {
            guard let node = find(key, in: roots), case let row = outline.row(forItem: node), row >= 0,
                let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? NSTableCellView
            else { return }
            let components = cell.draggingImageComponents
            let image = NSImage(size: cell.bounds.size, flipped: cell.isFlipped) { _ in
                for component in components { (component.contents as? NSImage)?.draw(in: component.frame) }
                return true
            }
            guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) else { return }
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            NSLog("MMJ sidebar pixels: drag image parts \(components.map { "\($0.key.rawValue) \(NSStringFromRect($0.frame))" })")
        }

        /// Whether row `key` is open ("open"), closed ("closed") or not shown ("-").
        func debugExpansion(_ key: String) -> String {
            guard let node = find(key, in: roots), outline.row(forItem: node) >= 0 else { return "-" }
            return outline.isItemExpanded(node) ? "open" : "closed"
        }

        /// Opens or closes row `key` as a click on its chevron does.
        func debugSetExpanded(_ key: String, _ expanded: Bool) {
            guard let node = find(key, in: roots) else { return }
            if expanded { outline.expandItem(node) } else { outline.collapseItem(node) }
        }

        /// Puts the row `key` at the top of the sidebar (its section header, for a "header." key).
        func debugScrollToRow(key: String) {
            guard let node = find(key, in: roots), case let row = outline.row(forItem: node), row >= 0,
                let scroll = outline.enclosingScrollView
            else { return }
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: outline.rect(ofRow: row).minY - clip.contentInsets.top))
            scroll.reflectScrolledClipView(clip)
            outline.layoutSubtreeIfNeeded()
        }

        /// The selection drawn as in a focused sidebar in the key window.
        func debugEmphasize() {
            outline.enumerateAvailableRowViews { rowView, _ in rowView.isEmphasized = true }
            outline.displayIfNeeded()
        }

        /// Starts renaming `key` in its row, as Rename does; whether it could.
        func debugBeginRename(key: String) -> Bool { beginRename(key: key, thenEdit: false) }

        /// The sidebar's rows, how many views they take, and the visible cells' frames and subviews.
        var debugRowViews: String {
            var views = 0
            outline.enumerateAvailableRowViews { rowView, _ in
                @MainActor func count(_ v: NSView) -> Int {
                    var total = 1
                    for sub in v.subviews { total += count(sub) }
                    return total
                }
                views += count(rowView)
            }
            let rows = outline.rows(in: outline.visibleRect)
            let cells = (rows.location..<(rows.location + min(rows.length, 3))).compactMap { row -> String? in
                guard let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) else { return nil }
                return "\(Swift.type(of: cell)) \(NSStringFromRect(cell.frame)): " + cell.subviews.map { "\(Swift.type(of: $0)) \(NSStringFromRect($0.frame))\($0.isHidden ? " hidden" : "")" }.joined(separator: ", ")
            }
            return "\(views) views in \(outline.numberOfRows) rows; " + cells.joined(separator: " | ")
        }

        /// Scrolls the rows by `points`, as the wheel would; logs the top row in view.
        func debugScroll(by points: CGFloat) {
            guard let scrollView = outline.enclosingScrollView else { return }
            let clip = scrollView.contentView
            clip.scroll(to: clip.constrainBoundsRect(clip.bounds.offsetBy(dx: 0, dy: points)).origin)
            scrollView.reflectScrolledClipView(clip)
            NSLog("MMJ sidebar scrolled to \(clip.bounds.minY), top row \(firstVisibleRow()?.key ?? "-")")
        }

        /// Selects the last row as a click would (without scrolling to it).
        func debugSelectLast() {
            outline.selectRowIndexes([outline.numberOfRows - 1], byExtendingSelection: false)
            debugLogLastRow("selected")
        }

        /// Shows `fraction` on the progress bar (nil: empties it).
        func debugProgress(_ fraction: Double?) {
            showProgress(fraction != nil, fraction: fraction ?? 0, texts: ["Downloading"])
            debugLogLastRow(fraction == nil ? "bar emptied" : "bar filled")
        }

        private func debugLogLastRow(_ step: String) {
            view.layoutSubtreeIfNeeded()
            let visible = outline.visibleRect
            let last = outline.rect(ofRow: outline.numberOfRows - 1)
            NSLog("MMJ sidebar \(step): last row \(last.minY)-\(last.maxY), rows in view to \(visible.maxY), scrolled \(visible.minY): \(last.maxY <= visible.maxY ? "in view" : "cut off")")
        }

        func debugDuplicate(key: String) {
            guard let node = find(key, in: roots) else { return NSLog("MMJ duplicate: no \(key)") }
            duplicate(node)
            NSLog("MMJ sidebar order: \(roots.map { "\($0.title): " + $0.children.map(\.title).joined(separator: ", ") }.joined(separator: " | "))")
        }
    #endif

    /// Selects a row by key (as a click would), opening the rows above it. Returns whether it exists.
    @discardableResult
    func select(key: String) -> Bool {
        guard let node = find(key, in: roots) else { return false }
        var row = outline.row(forItem: node)
        if row < 0 {
            // Inside a collapsed row: open its ancestors.
            reveal(node)
            row = outline.row(forItem: node)
        }
        guard row >= 0 else { return false }
        outline.selectRowIndexes([row], byExtendingSelection: false)
        outline.scrollRowToVisible(row)
        return true
    }

    var selectedKey: String? { selectedNode?.key }

    /// Selects the default item and notifies `onSelect`. The main sidebar shows its rows as the app last
    /// had them (`SavedSidebar`) at once, and counts them again off the main thread.
    func selectInitial() {
        #if DEBUG
            let start = MonotonicClock.now
            defer {
                if ProcessInfo.processInfo.environment["MMJ_DEBUG_LAUNCH"] != nil {
                    NSLog("MMJ launch sidebar: \(start.duration(to: .now)) on the main thread; rows \(debugBadges)")
                }
            }
        #endif
        if Self.main === self, showsStatus, let saved = SavedSidebar.load(from: model.store.directory) {
            reload(keepingCounts: true, reusing: saved.nodes())
            reloadInBackground()
        } else {
            reload()
        }
        if let node = selectedNode { onSelect?(node) }
        if Self.main === self { saveOnQuit() }
    }

    /// Keeps the rows and counts for the next launch (`SavedSidebar`): at most every minute as they
    /// change, and as the app quits.
    private func saveForNextLaunch(now: Bool = false) {
        guard Self.main === self, showsStatus, !roots.isEmpty,
            now || lastSaved.map({ $0.duration(to: .now) > .seconds(60) }) ?? true
        else { return }
        lastSaved = .now
        let (saved, directory) = (SavedSidebar(roots), model.store.directory)
        if now {
            try? saved.save(to: directory)  // before the app is gone
        } else {
            Task.detached(priority: .utility) { try? saved.save(to: directory) }
        }
    }

    private var lastSaved: MonotonicClock.Instant?

    /// Opens the rows above a node to show it, without remembering them as opened: rows stay as the
    /// user left them, so a mailbox the app selects itself (Inbox when the last one is gone, Go to Mailbox,
    /// Back) doesn't reopen a row the user keeps closed at the next launch.
    private func reveal(_ node: SidebarNode) {
        revealing = true
        defer { revealing = false }
        for ancestor in ancestors(of: node) { outline.expandItem(ancestor) }
    }

    private var revealing = false

    private func expandRemembered(_ nodes: [SidebarNode]) {
        for node in nodes where expandedKeys.contains(node.key) {
            outline.expandItem(node)
            expandRemembered(node.children)
        }
    }

    func node(forKey key: String) -> SidebarNode? { find(key, in: roots) }

    /// Whether the mailbox is Sent or Drafts (unified or an account's), or sits inside one: mail sent,
    /// whose list shows To in place of From.
    func holdsSentMail(_ key: String) -> Bool {
        var current: String? = key
        var steps = 0
        while let key = current, steps < 64 {
            if let node = node(forKey: key) {
                var role = node.role
                if case .role(let unified)? = node.scope { role = unified }
                if role == "sent" || role == "drafts" { return true }
            }
            current = MailboxColors.parents[key]
            steps += 1
        }
        return false
    }

    private static func node(scope: MessageScope, in nodes: [SidebarNode]) -> SidebarNode? {
        for node in nodes {
            if node.scope == scope { return node }
            if let hit = Self.node(scope: scope, in: node.children) { return hit }
        }
        return nil
    }

    private func find(_ key: String, in nodes: [SidebarNode]) -> SidebarNode? {
        for node in nodes {
            if node.key == key { return node }
            if let hit = find(key, in: node.children) { return hit }
        }
        return nil
    }

    /// The sidebar's tree. Without `counts` the unread counts of smart and special mailboxes aren't
    /// queried. With `reuse` (the rows as they were, by key) those rows keep their counts and generated
    /// submailboxes: only rows new since are queried. With `counter`, smart mailboxes are counted from the
    /// messages changed since its last build. Mailboxes in `hiding` are left out (being deleted).
    /// Runs off the main thread too (see `reloadInBackground`): it reads only the store and the defaults;
    /// account rows get their sync states from `refreshStatuses`.
    nonisolated static func buildTree(
        store: MailStore, counts withCounts: Bool = true, reuse: [String: SidebarNode]? = nil, counter: SmartCounter? = nil,
        hiding: Set<Int64> = []
    ) -> [SidebarNode] {
        // Smart mailboxes' counts from the messages changed since the last build, when counting them all.
        let counter = withCounts && reuse == nil && (try? counter?.refresh()) != nil ? counter : nil
        #if DEBUG
            if let counter, ProcessInfo.processInfo.environment["MMJ_DEBUG_COUNTS"] != nil {
                let wrong = (try? counter.mismatches()) ?? ["couldn't check"]
                NSLog("MMJ counts: \(wrong.isEmpty ? "all as counted anew" : wrong.joined(separator: "; "))")
            }
        #endif
        let accounts = (try? store.accounts()) ?? []
        let mailboxes = ((try? store.mailboxes()) ?? []).filter { !hiding.contains($0.id) }
        let smart = (try? store.smartMailboxes()) ?? []
        /// A row's unread count, when counting and the row is new (kept rows get theirs back at the end).
        func count(_ key: String, _ scope: MessageScope) -> Int? {
            guard withCounts, reuse?[key] == nil else { return nil }
            if case .smart(let id) = scope, let unread = counter?.unreadCount(smart: id) { return unread }
            if let unread = counter?.unreadCount(scope: scope) { return unread }
            return (try? store.count(scope: scope, counting: .unread)) ?? 0
        }
        let counts = (try? store.counts(
            flaggedByMailbox: SubmailboxSettings.settings(for: "unified.flagged").splitsBySource)) ?? MailStore.Counts()
        let roles = Set(mailboxes.compactMap(\.role))

        let unified = SidebarNode(key: "header.mailboxes", kind: .header, title: "Mailboxes")
        let unifiedItems: [(String, String, String)] = [
            ("inbox", "Inbox", "tray"), ("drafts", "Drafts", "doc"), ("sent", "Sent Messages", "paperplane"),
            ("archive", "Archive", "archivebox"), ("junk", "Junk", "xmark.bin"), ("trash", "Deleted Messages", "trash"),
        ]
        let accountsByID = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        for (role, title, symbol) in unifiedItems where role == "inbox" || roles.contains(role) {
            let node = SidebarNode(key: "unified.\(role)", kind: .unified, title: title, symbol: symbol, scope: .role(role))
            node.badge = counts.unreadByRole[role] ?? 0
            node.countedFromMailboxes = true
            node.children = submailboxes(of: node, store: store, mailboxes: mailboxes, accounts: accountsByID, counts: counts, reuse: reuse)
            // Smart mailboxes made inside it, before its submailboxes.
            node.children = smartNodes(
                smart, inside: MessageScope.role(role).key, store: store, accounts: accountsByID, count: count, reuse: reuse,
                counter: counter)
                + node.children
            narrow(node, store: store, count: count)
            unified.children.append(node)
        }
        let all = SidebarNode(key: "unified.all", kind: .unified, title: "All Messages", symbol: "envelope", scope: .allMessages)  // MailMate's
        all.badge = count(all.key, .allMessages) ?? 0
        all.children = submailboxes(of: all, store: store, mailboxes: mailboxes, accounts: accountsByID, counts: counts, reuse: reuse)
        narrow(all, store: store, count: count)
        // MailMate's special mailbox for everything, Junk and Deleted Messages included.
        let everything = SidebarNode(
            key: "unified.everything", kind: .unified, title: "All / Junk / Deleted", symbol: "envelope", scope: .everything)
        everything.badge = count(everything.key, .everything) ?? 0
        everything.children = smartNodes(
            smart, inside: MessageScope.everything.key, store: store, accounts: accountsByID, count: count, reuse: reuse,
            counter: counter)
        all.children = [everything]
            + smartNodes(
                smart, inside: MessageScope.allMessages.key, store: store, accounts: accountsByID, count: count, reuse: reuse,
                counter: counter)
            + all.children
        unified.children.append(all)
        unified.children += smartNodes(smart, store: store, accounts: accountsByID, count: count, reuse: reuse, counter: counter)
        unified.children = ordered(unified.children)
        // Special mailboxes placed inside smart ones go there, after its own smart submailboxes.
        for placement in (try? store.specialPlacements()) ?? [] {
            guard let special = unified.children.first(where: { $0.kind == .unified && $0.scope?.key == placement.key }),
                let parent = node(withKey: "smart.\(placement.parentId)", in: [unified]), !contains(special, parent)
            else { continue }
            unified.children.removeAll { $0 === special }
            let at = parent.children.lastIndex { $0.kind == .smart || $0.kind == .unified }.map { $0 + 1 } ?? 0
            parent.children.insert(special, at: at)
        }

        let sources = SidebarNode(key: "header.sources", kind: .header, title: "Sources")
        let byAccount = Dictionary(grouping: mailboxes, by: \.accountId)
        for account in accounts {
            let node = SidebarNode(
                key: "account.\(account.id)", kind: .account, title: account.name,
                symbol: MailboxSymbols.symbol(for: account),
                scope: .account(account.id), accountId: account.id)
            node.badge = counts.unreadByAccount[account.id] ?? 0
            node.countedFromMailboxes = true
            node.children = Self.mailboxTree(byAccount[account.id] ?? [], accountId: account.id)
            sources.children.append(node)
        }
        let roots = [unified, sources]
        if withCounts { DisplayedCounts.apply(to: roots, store: store, counting: { reuse?[$0.key] == nil }) }
        if let reuse {
            // Rows that were here keep their queried counts (displayed counts too); only new ones are
            // counted. The mailboxes' own counts are as they are now (an action just changed them).
            func keep(_ nodes: [SidebarNode]) {
                for n in nodes {
                    if let old = reuse[n.key], !n.countedFromMailboxes { n.badge = old.badge }
                    keep(n.children)
                }
            }
            keep(roots)
        }
        return roots
    }

    /// Smart mailboxes, nested as the user arranged them, each with its unread count (from `count`) and
    /// the submailboxes of its Submailboxes tab (as they were, for a row in `reuse`).
    /// The top-level ones, or with `inside` those inside that special mailbox (by its scope key).
    nonisolated private static func smartNodes(
        _ smart: [SmartMailboxRecord], inside special: String? = nil, store: MailStore, accounts: [String: AccountRecord],
        count: (String, MessageScope) -> Int?, reuse: [String: SidebarNode]?, counter: SmartCounter?
    ) -> [SidebarNode] {
        let byParent = Dictionary(grouping: smart, by: \.parentId)
        func nodes(_ parent: Int64?) -> [SidebarNode] {
            (byParent[parent] ?? []).filter { parent != nil || $0.parentKey == special }.map { record in
                let node = SidebarNode(
                    key: "smart.\(record.id)", kind: .smart, title: record.name, symbol: record.definition.icon ?? smartSymbol,
                    scope: .smart(record.id))
                node.badge = count(node.key, .smart(record.id)) ?? 0
                let generated = reuse?[node.key].map { $0.children.filter(\.isGenerated) }
                node.children = nodes(record.id) + (generated ?? splitNodes(record, store: store, accounts: accounts, counter: counter))
                return node
            }
        }
        return nodes(nil)
    }

    /// Smart mailboxes' default icon: a gear, as MailMate's.
    nonisolated static let smartSymbol = "gearshape"

    /// A smart mailbox's Submailboxes tab as sidebar rows: a child per value, or per account; with both,
    /// the accounts, each with its own values (as unified mailboxes group sources by account).
    nonisolated private static func splitNodes(
        _ record: SmartMailboxRecord, store: MailStore, accounts: [String: AccountRecord], counter: SmartCounter?
    ) -> [SidebarNode] {
        let split = record.definition.split
        func values(account: String?) throws -> [(value: String, unread: Int)] {
            if let counter { return try counter.values(smart: record.id, field: split.field, account: account) }
            return try store.smartValues(id: record.id, field: split.field, account: account)
        }
        func valueNodes(account: String?) -> [SidebarNode] {
            guard split.byValue, let values = try? values(account: account),
                !(split.unlessOnlyOne && values.count < 2)
            else { return [] }
            return values.map { value, unread in
                let scope: MessageScope = account.map { .smartAccountValue(record.id, $0, split.field, value) }
                    ?? .smartValue(record.id, split.field, value)
                let node = SidebarNode(
                    key: "smart.\(record.id)\(account.map { ".account.\($0)" } ?? "").value.\(value.lowercased())", kind: .mailbox,
                    title: value.isEmpty ? "Other" : value, scope: scope, accountId: account)
                node.isGenerated = true
                node.badge = unread
                return node
            }
        }
        guard split.byAccount, let list = counter?.accounts(smart: record.id) ?? (try? store.smartAccounts(id: record.id))
        else { return valueNodes(account: nil) }
        let sorted = list.compactMap { entry in accounts[entry.accountId].map { ($0, entry.unread) } }
            .sorted { AccountRecord.ordered($0.0, $1.0) }
        return sorted.map { account, unread in
            let node = SidebarNode(
                key: "smart.\(record.id).account.\(account.id)", kind: .mailbox, title: account.name,
                scope: .smartAccount(record.id, account.id), accountId: account.id)
            node.isGenerated = true
            node.badge = unread
            node.children = valueNodes(account: account.id)
            return node
        }
    }

    // MARK: Order

    /// The Mailboxes section's order, as dragged: special and smart mailboxes mixed, by key.
    nonisolated static let orderDefaultsKey = "SidebarMailboxOrder"

    /// `nodes` in the saved order; ones not in it (new smart mailboxes) keep their place after the
    /// one before them.
    nonisolated private static func ordered(_ nodes: [SidebarNode]) -> [SidebarNode] {
        let saved = UserDefaults.standard.stringArray(forKey: orderDefaultsKey) ?? []
        guard !saved.isEmpty else { return nodes }
        let rank = Dictionary(saved.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        var result = nodes.filter { rank[$0.key] != nil }.sorted { rank[$0.key]! < rank[$1.key]! }
        for (index, node) in nodes.enumerated() where rank[node.key] == nil {
            let before = nodes[..<index].last { rank[$0.key] != nil || result.contains($0) }
            let at = before.flatMap { b in result.firstIndex { $0 === b } }.map { $0 + 1 } ?? result.count
            result.insert(node, at: at)
        }
        return result
    }

    /// A special mailbox whose Conditions tab narrows it: its submailboxes show only what it shows, and
    /// its counts come from here (the server's count the whole mailboxes).
    nonisolated private static func narrow(_ node: SidebarNode, store: MailStore, count: (String, MessageScope) -> Int?) {
        guard let key = node.scope?.key, store.hasSpecialCondition(key: key) else { return }
        node.countedFromMailboxes = false
        if let scope = node.scope, let n = count(node.key, scope) { node.badge = n }
        func wrap(_ nodes: [SidebarNode]) {
            for child in nodes {
                child.countedFromMailboxes = false
                if let scope = child.scope?.base {  // once: a row kept from before is wrapped already
                    child.scope = .within(key, scope)
                    if let n = count(child.key, .within(key, scope)) { child.badge = n }
                }
                wrap(child.children)
            }
        }
        wrap(node.children)
    }

    /// MailMate's submailboxes of a unified mailbox. For a role (Inbox, Sent, ...) one per account's
    /// mailbox of that role (one per account, so by source and by account agree), named after the account.
    /// For Flagged and All Messages, by account: each account; by source: each mailbox holding such mail
    /// ("Inbox – Alice"); Source with "each account": accounts, each with its sources.
    /// By another field (From, Subject, ...): a child per value, as a smart mailbox's; with "each
    /// account", the accounts (or their mailboxes of the role), each with its own values.
    nonisolated private static func submailboxes(
        of node: SidebarNode, store: MailStore, mailboxes: [MailboxRecord], accounts: [String: AccountRecord],
        counts: MailStore.Counts, reuse: [String: SidebarNode]?
    ) -> [SidebarNode] {
        let settings = SubmailboxSettings.settings(for: node.key)
        guard settings.splits, let scope = node.scope else { return [] }
        let order: (MailboxRecord, MailboxRecord) -> Bool = { a, b in
            let x = accounts[a.accountId]!, y = accounts[b.accountId]!
            if x.id != y.id { return AccountRecord.ordered(x, y) }
            return a.name.lowercased() < b.name.lowercased()
        }
        let known = mailboxes.filter { accounts[$0.accountId] != nil }
        func child(_ key: String, _ title: String, _ scope: MessageScope, accountId: String, badge: Int, role: String?) -> SidebarNode {
            let child = SidebarNode(
                key: "\(node.key).\(key)", kind: .mailbox, title: title, scope: scope, accountId: accountId)
            child.isGenerated = true
            child.role = role
            child.badge = badge
            child.countedFromMailboxes = true
            return child
        }
        func source(_ box: MailboxRecord) -> String { "\(box.name) – \(accounts[box.accountId]!.name)" }
        /// The values of `field` among the messages of `parent` (the unified mailbox, or one of its accounts);
        /// as they were, for a row in `reuse`.
        func valueNodes(_ field: SmartField, of parent: SidebarNode) -> [SidebarNode] {
            if let old = reuse?[parent.key] { return old.children.filter(\.isGenerated) }
            guard let scope = parent.scope, let values = try? store.values(of: field, in: scope),
                !(settings.unlessOnlyOne && values.count < 2)
            else { return [] }
            return values.map { value, unread in
                let child = SidebarNode(
                    key: "\(parent.key).value.\(value.lowercased())", kind: .mailbox, title: value.isEmpty ? "Other" : value,
                    scope: .value(scope, field, value), accountId: parent.accountId)
                child.isGenerated = true
                child.badge = unread
                return child
            }
        }

        var children: [SidebarNode]
        switch scope {
        case .role(let role):
            children = known.filter { $0.role == role }.sorted(by: order).map { box in
                child(box.accountId, accounts[box.accountId]!.name, .mailbox(box.id), accountId: box.accountId,
                      badge: box.unreadEmails, role: role)
            }
            if let field = settings.valueField {
                guard settings.byAccount else { return valueNodes(field, of: node) }
                for account in children { account.children = valueNodes(field, of: account) }
                return children
            }
        case .flagged, .allMessages:
            let flagged = scope == .flagged
            let sources = known.filter {
                flagged ? (counts.flaggedByMailbox[$0.id] ?? 0) > 0 : counts.mailboxesWithMail.contains($0.id)
            }.sorted(by: order)
            func sourceNodes(_ boxes: [MailboxRecord]) -> [SidebarNode] {
                boxes.map { box in
                    child("src.\(box.id)", source(box), flagged ? .flaggedInMailbox(box.id) : .mailbox(box.id),
                          accountId: box.accountId, badge: flagged ? counts.flaggedByMailbox[box.id] ?? 0 : box.unreadEmails, role: box.role)
                }
            }
            if settings.splitsByAccount {
                let ids = Set(sources.map(\.accountId))
                children = accounts.values.filter { ids.contains($0.id) }.sorted(by: AccountRecord.ordered)
                    .map { account in
                        let node = child(
                            "acct.\(account.id)", account.name, flagged ? .flaggedInAccount(account.id) : .allInAccount(account.id),
                            accountId: account.id,
                            badge: flagged ? counts.flaggedByAccount[account.id] ?? 0
                                : sources.filter { $0.accountId == account.id }.reduce(0) { $0 + $1.unreadEmails },
                            role: nil)
                        if settings.splitsBySource { node.children = sourceNodes(sources.filter { $0.accountId == account.id }) }
                        if let field = settings.valueField { node.children = valueNodes(field, of: node) }
                        return node
                    }
                if settings.valueField != nil { return children }
            } else if let field = settings.valueField {
                return valueNodes(field, of: node)
            } else {
                children = sourceNodes(sources)
            }
        default:
            children = []
        }
        return settings.unlessOnlyOne && children.count < 2 ? [] : children
    }

    nonisolated private static func mailboxTree(_ boxes: [MailboxRecord], accountId: String) -> [SidebarNode] {
        let roleOrder = ["inbox", "drafts", "sent", "archive", "junk", "trash"]
        let children = Dictionary(grouping: boxes, by: { $0.parentRemoteId ?? "" })
        func build(_ parent: String) -> [SidebarNode] {
            (children[parent] ?? []).sorted { a, b in
                let ra = a.role.flatMap(roleOrder.firstIndex) ?? 99
                let rb = b.role.flatMap(roleOrder.firstIndex) ?? 99
                return (ra, a.sortOrder, a.name.lowercased()) < (rb, b.sortOrder, b.name.lowercased())
            }.map { box in
                let node = SidebarNode(
                    key: "mailbox.\(accountId).\(box.remoteId)", kind: .mailbox, title: box.name,
                    symbol: Self.symbol(forRole: box.role), scope: .mailbox(box.id), accountId: accountId)
                node.role = box.role
                node.badge = box.unreadEmails
                node.countedFromMailboxes = true
                node.children = build(box.remoteId)
                return node
            }
        }
        return build("")
    }

    nonisolated static func symbol(forRole role: String?) -> String {
        switch role {
        case "inbox": "tray"
        case "sent": "paperplane"
        case "drafts": "doc"
        case "archive": "archivebox"
        case "junk": "xmark.bin"
        case "trash": "trash"
        default: "folder"
        }
    }

    // MARK: Drag and drop

    private static let dragType = NSPasteboard.PasteboardType("com.mailmatej.sidebar-node")

    /// What can be dragged, here and in the mailbox editor's sidebar (as in MailMate): the special and
    /// smart mailboxes, in Mailboxes. Either sidebar's move refreshes both.
    private func isDraggable(_ node: SidebarNode) -> Bool {
        // Special mailboxes at the top or placed in a smart mailbox (not All / Junk / Deleted, part of All Messages).
        // Accounts aren't: they're always by description, A to Z.
        return (node.kind == .unified && node.key != "unified.everything") || node.kind == .smart
    }

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? SidebarNode, isDraggable(node) else { return nil }
        let item = NSPasteboardItem()
        item.setString(node.key, forType: Self.dragType)
        return item
    }

    private func dragged(_ info: NSDraggingInfo) -> SidebarNode? {
        info.draggingPasteboard.string(forType: Self.dragType).flatMap { find($0, in: roots) }
    }

    /// Where a drop may go: special mailboxes anywhere among Mailboxes, or into (onto, or among the
    /// mailboxes in) a smart mailbox not inside themselves; smart mailboxes there too, or into another
    /// smart mailbox likewise.
    func outlineView(
        _ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard let node = dragged(info), let target = item as? SidebarNode else { return [] }
        switch node.kind {
        case .unified:
            if target.key == "header.mailboxes" { return index >= 0 ? .move : [] }
            guard target.kind == .smart, !Self.contains(node, target) else { return [] }
            // After its smart submailboxes, among the special mailboxes placed there.
            let start = target.children.prefix { $0.kind == .smart }.count
            let placed = target.children.filter { $0.kind == .unified }.count
            return index == -1 || (index >= start && index <= start + placed) ? .move : []
        case .smart:
            if target.key == "header.mailboxes" { return index >= 0 ? .move : [] }
            guard target.kind == .smart || target.kind == .unified, target !== node, !Self.contains(node, target) else { return [] }
            // Among its smart mailboxes, which follow any built-in rows (All / Junk / Deleted).
            let lead = target.children.prefix { $0.kind != .smart }.count
            let smartChildren = target.children.filter { $0.kind == .smart }.count
            return index == -1 || (index >= lead && index <= lead + smartChildren) ? .move : []
        default:
            return []
        }
    }

    nonisolated private static func node(withKey key: String, in nodes: [SidebarNode]) -> SidebarNode? {
        for node in nodes {
            if node.key == key { return node }
            if let found = self.node(withKey: key, in: node.children) { return found }
        }
        return nil
    }

    nonisolated private static func contains(_ node: SidebarNode, _ other: SidebarNode) -> Bool {
        node.children.contains { $0 === other || contains($0, other) }
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let node = dragged(info), let target = item as? SidebarNode else { return false }
        return move(node, into: target, at: index)
    }

    /// Drops `node` into `target` at child `index` (-1: onto it), saving the new order.
    @discardableResult
    private func move(_ node: SidebarNode, into target: SidebarNode, at index: Int) -> Bool {
        switch node.kind {
        case .unified where target.kind == .smart:
            guard case .smart(let parent)? = target.scope, let key = node.scope?.key else { return false }
            let placed = target.children.filter { $0.kind == .unified }
            let start = target.children.prefix { $0.kind == .smart }.count
            let old = placed.firstIndex { $0 === node } ?? Int.max
            let position = index - start
            let at = index == -1 ? placed.count : (position > old ? position - 1 : position)
            try? model.store.placeSpecialMailbox(key: key, inside: parent, index: at)
        case .unified where target.key == "header.mailboxes",
             .smart where target.key == "header.mailboxes":
            if node.kind == .unified, let key = node.scope?.key {  // out of any smart mailbox it was in
                try? model.store.placeSpecialMailbox(key: key, inside: nil, index: 0)
            }
            var keys = target.children.map(\.key).filter { $0 != node.key }
            let old = target.children.firstIndex { $0 === node } ?? Int.max
            keys.insert(node.key, at: min(index > old ? index - 1 : index, keys.count))
            UserDefaults.standard.set(keys, forKey: Self.orderDefaultsKey)
            if case .smart(let id)? = node.scope {
                // Out of any smart mailbox it was in, placed as among the other top-level smart mailboxes.
                let position = keys.prefix { $0 != node.key }.filter { $0.hasPrefix("smart.") }.count
                try? model.store.moveSmartMailbox(id: id, toParent: nil, index: position)
            }
        case .smart:
            guard case .smart(let id)? = node.scope, let targetScope = target.scope else { return false }
            let siblings = target.children.filter { $0.kind == .smart }
            let lead = target.children.prefix { $0.kind != .smart }.count
            let old = siblings.firstIndex { $0 === node } ?? Int.max
            let position = index - lead
            let at = index == -1 ? siblings.count : (position > old ? position - 1 : position)
            if case .smart(let parent) = targetScope {
                try? model.store.moveSmartMailbox(id: id, toParent: parent, index: at)
            } else {  // into a special mailbox
                try? model.store.moveSmartMailbox(id: id, toParent: nil, parentKey: targetScope.key, index: at)
            }
        default:
            return false
        }
        model.refreshNow()
        return true
    }

    // MARK: Data source

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        (item as? SidebarNode)?.children.count ?? roots.count
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        (item as? SidebarNode)?.children[index] ?? roots[index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        !((item as? SidebarNode)?.children.isEmpty ?? true)
    }

    // MARK: Delegate

    // Headers aren't AppKit group rows: the source-list style puts 13 pt of space above every group row
    // but the first, where MailMate keeps "Sources" close to the rows above it. (Their look is ours anyway.)

    /// Section headers as MailMate spaces them (measured at 1x): 15 px from the toolbar to the title's
    /// capitals, 28 px from them to the middle of the first row.
    func outlineView(_ outlineView: NSOutlineView, heightOfRowByItem item: Any) -> CGFloat {
        guard let node = item as? SidebarNode, node.kind == .header else { return outlineView.rowHeight }
        return node === roots.first ? SidebarHeaderCell.firstRowHeight : SidebarHeaderCell.rowHeight
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        (item as? SidebarNode)?.kind != .header
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        if node.kind == .header {
            let id = NSUserInterfaceItemIdentifier("header")
            let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? SidebarHeaderCell ?? SidebarHeaderCell(identifier: id)
            cell.title = node.title
            cell.isFirst = node === roots.first
            cell.isHidingSection = hiddenSections.contains(node.key)
            cell.onToggle = { [weak self] in self?.toggleSection(node) }
            return cell
        }
        let id = NSUserInterfaceItemIdentifier("item")
        let cell = outlineView.makeView(withIdentifier: id, owner: nil) as? SidebarCell ?? SidebarCell(identifier: id)
        cell.configure(node, plain: !showsStatus)
        return cell
    }

    /// Hide or Show on a section header: folds the section away or brings it back (with its folders as
    /// they were), as in MailMate.
    private func toggleSection(_ node: SidebarNode) {
        if outline.isItemExpanded(node) {
            outline.animator().collapseItem(node)
            hiddenSections.insert(node.key)
        } else {
            outline.animator().expandItem(node)
            expandRemembered(node.children)
            hiddenSections.remove(node.key)
        }
        UserDefaults.standard.set(Array(hiddenSections), forKey: "SidebarHiddenSections")
        let row = outline.row(forItem: node)
        if row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarHeaderCell {
            cell.isHidingSection = hiddenSections.contains(node.key)
        }
    }

    private static let rowViewIdentifier = NSUserInterfaceItemIdentifier("SidebarRow")

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        guard (item as? SidebarNode)?.kind != .header else { return nil }
        if let reused = outlineView.makeView(withIdentifier: Self.rowViewIdentifier, owner: self) as? SidebarRowView {
            return reused
        }
        let row = SidebarRowView()
        row.identifier = Self.rowViewIdentifier
        return row
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard let node = selectedNode else { return }
        if remembersSelection {
            UserDefaults.standard.set(node.key, forKey: Self.lastMailboxDefaultsKey)
        }
        guard !suppressSelection else { return }
        onSelect?(node)
    }

    /// Whether the selected mailbox is kept for the next launch (the main window's sidebar).
    var remembersSelection = false
    /// The mailbox a sidebar with nothing selected yet starts on, instead of Inbox (the mailbox editor's,
    /// on the mailbox it opens for): starting on Inbox opened the row Inbox was placed in.
    var startKey: String?
    private static let lastMailboxDefaultsKey = "LastMailbox"

    /// The rows above a node, outermost first.
    private func ancestors(of node: SidebarNode) -> [SidebarNode] {
        func path(_ nodes: [SidebarNode], _ trail: [SidebarNode]) -> [SidebarNode]? {
            for n in nodes {
                if n === node { return trail }
                if let found = path(n.children, trail + [n]) { return found }
            }
            return nil
        }
        return path(roots, []) ?? []
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SidebarNode, node.kind != .header else { return }
        if revealing { return }  // opened to show a selection, not by the user
        remember(node.key, expanded: true)
        if !isReloading { refreshStatusesAfterAnimation() }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? SidebarNode, node.kind != .header else { return }
        remember(node.key, expanded: false)
        if !isReloading { refreshStatusesAfterAnimation() }
    }

    /// Keeps a row open or closed across launches (the last sidebar changed is what the next launch
    /// starts with), and tells the partner sidebar when the user did it.
    private func remember(_ key: String, expanded: Bool) {
        guard !isReloading, !following else { return }
        if expanded { expandedKeys.insert(key) } else { expandedKeys.remove(key) }
        UserDefaults.standard.set(Array(expandedKeys), forKey: Self.expandedDefaultsKey)
        NotificationCenter.default.post(name: Self.expansionDidChange, object: self, userInfo: ["key": key, "expanded": expanded])
    }

    private var statusRefreshPending = false

    /// Expanding or collapsing only changes whether a row shows its children's activity; reconfiguring
    /// the rows during the outline's slide made it stutter, so the refresh waits until it's done.
    private func refreshStatusesAfterAnimation() {
        guard !statusRefreshPending else { return }
        statusRefreshPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            statusRefreshPending = false
            refreshStatuses()
        }
    }

    // MARK: Context menu

    /// The Mailbox menu's items, for the clicked mailbox: New Smart Mailbox, its commands, Synchronize.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let node = outline.item(atRow: outline.clickedRow) as? SidebarNode else { return }
        fillContextMenu(menu, for: node)
    }

    private func fillContextMenu(_ menu: NSMenu, for node: SidebarNode) {
        func item(_ title: String, _ action: Selector) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.representedObject = node
            item.target = self
            return item
        }
        var groups = menuGroups(for: node)
        if (node.kind != .header || node.key == "header.mailboxes") && !node.isGenerated {
            groups.insert([item("New Smart Mailbox", #selector(newSmartMailboxClicked(_:)))], at: 0)
        }
        if node.kind != .header {
            let sync = item(synchronizeTitle(for: node), #selector(synchronizeClicked(_:)))
            if !canSynchronize(node) { sync.action = nil }
            groups.append([sync] + syncStatusItems(for: node))
        }
        for (index, group) in groups.enumerated() {
            if index > 0 { menu.addItem(.separator()) }
            group.forEach(menu.addItem)
        }
    }

    /// A mailbox's commands, grouped as MailMate's Mailbox menu groups them: the account; Displayed
    /// Count, Color and Symbol; editing the mailbox; its messages; its rules. The Mailbox menu (for the
    /// selected mailbox) and the sidebar's context menu (for the clicked one) show these, between New
    /// Smart Mailbox and Synchronize.
    func menuGroups(for node: SidebarNode) -> [[NSMenuItem]] {
        func item(_ title: String, _ action: Selector, _ object: Any? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.representedObject = object ?? node
            item.target = self
            return item
        }
        var groups: [[NSMenuItem]] = []
        // In a viewer window: the mailbox in a new tab or window (MailMate's Open in New Tab / Window).
        if onOpenInViewer != nil, node.scope != nil {
            groups.append([
                item("Open in New Tab", #selector(openInNewTabClicked(_:))),
                item("Open in New Window", #selector(openInNewWindowClicked(_:))),
            ])
        }
        // MailMate's "New IMAP Mailbox in “…”…" (without the account's type: "Smart" tells the other apart)
        // and "Edit IMAP Account…", naming it.
        let kind = node.accountId.flatMap { (try? model.store.account(id: $0))?.displayKind }
        var account: [NSMenuItem] = []
        if kind != nil, canHoldMailboxes(node) {
            let new = item("New Mailbox in “\(node.title)”…", #selector(newMailboxClicked(_:)))
            if node.accountId.map(model.isOffline) == true || node.key.contains(MailStore.pendingMailboxPrefix) { new.action = nil }
            account.append(new)
        }
        if node.kind == .account, let kind, let accountId = node.accountId {
            account.append(item("Edit \(kind) Account…", #selector(editAccountClicked(_:)), accountId))
        }
        groups.append(account)
        if node.kind != .header {
            let count = NSMenuItem(title: "Displayed Count", action: nil, keyEquivalent: "")
            count.submenu = countMenu(for: node)
            let color = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
            color.submenu = colorMenu(for: node)
            let symbol = NSMenuItem(title: "Symbol", action: nil, keyEquivalent: "")
            symbol.submenu = symbolMenu(for: node)
            groups.append([count, color, symbol])
        }
        if node.kind == .smart {
            groups.append([
                // MailMate's titles: "Mailbox", as for any mailbox (only New Smart Mailbox says "Smart").
                item("Edit Mailbox…", #selector(editMailboxClicked(_:))),
                item("Rename Mailbox…", #selector(renameClicked(_:))),
                item("Delete Mailbox", #selector(deleteSmartClicked(_:))),
                item("Duplicate Mailbox", #selector(duplicateClicked(_:))),
            ])
        } else if isServerMailbox(node) {
            // As a smart mailbox's, without Edit and Duplicate. Left out where they never apply (Rename for
            // a name the server fixes, Delete for Inbox, Sent and the like); greyed out where they can't now.
            var items: [NSMenuItem] = []
            if !hasFixedName(node) {
                let rename = item("Rename Mailbox…", #selector(renameClicked(_:)))
                if !canRename(node) { rename.action = nil }
                items.append(rename)
            }
            if node.role == nil {
                let delete = item("Delete Mailbox", #selector(deleteMailboxClicked(_:)))
                if !canDelete(node) { delete.action = nil }
                items.append(delete)
            }
            groups.append(items)
        } else if node.kind == .unified {
            groups.append([item("Edit Mailbox…", #selector(editMailboxClicked(_:)))])
        } else if node.kind == .account {
            groups.append([item("Rename Source…", #selector(renameClicked(_:))), item("Remove Source", #selector(removeClicked(_:)))])
        }
        if node.kind != .header {
            groups.append(messageItems(node))
            groups.append((applyRulesItem(node).map { [$0] } ?? []) + [item("Edit Rules…", #selector(editRulesClicked(_:)))])
        }
        if let type = mailboxTypeItem(node) { groups.append([type]) }
        return groups.filter { !$0.isEmpty }
    }

    /// MailMate's title for Synchronize: the mailbox's name in quotes, except for a smart (or unified)
    /// mailbox, which is synchronized through the mailboxes it's built on.
    func synchronizeTitle(for node: SidebarNode?) -> String {
        guard let node, node.kind != .header, node.kind != .smart, node.kind != .unified else { return "Synchronize" }
        return "Synchronize “\(node.title)”"
    }

    /// Synchronizes the accounts a mailbox's mail comes from (all of them for none).
    func synchronize(_ node: SidebarNode?) {
        guard let node, node.kind != .header, let accounts = sourceAccounts(of: node) else { return model.syncAll() }
        accounts.forEach(model.sync(accountId:))
    }

    @objc private func synchronizeClicked(_ sender: NSMenuItem) {
        synchronize(sender.representedObject as? SidebarNode)
    }

    /// Not for an offline account or its mailboxes: only Take Online brings them back.
    func canSynchronize(_ node: SidebarNode?) -> Bool {
        guard let id = node?.accountId else { return true }
        return !model.isOffline(accountId: id)
    }

    /// Edit Rules…: the mailbox editor's Rules tab for the mailbox.
    @objc private func editRulesClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode else { return }
        MailboxEditorWindowController.show(key: node.key, model: model, over: view.window, tab: .rules)
    }

    /// MailMate's Apply Rules of “…” ▸ Selected Messages / All Messages: the mailbox's rules on the list
    /// shown, so for another mailbox than the one shown, “to Current List”. Greyed out for a mailbox
    /// without rules.
    private func applyRulesItem(_ node: SidebarNode) -> NSMenuItem? {
        guard let scope = node.scope else { return nil }
        let other = node.key != selectedNode?.key
        let item = NSMenuItem(title: "Apply Rules of “\(node.title)”\(other ? " to Current List" : "")", action: nil, keyEquivalent: "")
        item.identifier = Self.applyRulesID
        if model.hasRules(mailboxKey: scope.key) { item.submenu = Self.applyRulesMenu(for: node) }
        return item
    }

    /// Marks the Apply Rules item, which the Mailbox menu swaps for the one it keeps.
    static let applyRulesID = NSUserInterfaceItemIdentifier("applyRules")

    /// Selected Messages (⌥⌘L) and All Messages (⌃⌥⌘L), done by the window, which knows the list (and
    /// greys them out for a mailbox without rules): `node`'s rules, or with none, the shown mailbox's.
    static func applyRulesMenu(for node: SidebarNode?) -> NSMenu {
        let menu = NSMenu()
        for (title, action, modifiers) in [
            ("Selected Messages", #selector(MainWindowController.applyRulesToSelection(_:)), NSEvent.ModifierFlags([.command, .option])),
            ("All Messages", #selector(MainWindowController.applyRulesToList(_:)), [.command, .option, .control]),
        ] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "l")
            item.keyEquivalentModifierMask = modifiers
            item.representedObject = node
        }
        return menu
    }

    /// What goes under Synchronize, as in MailMate: Take “account” Offline for an account (then why its
    /// last sync failed, as a greyed-out line), or Take “account” Online for an offline account or one
    /// of its mailboxes.
    func syncStatusItems(for node: SidebarNode) -> [NSMenuItem] {
        guard let accountId = node.accountId else { return [] }
        let offline = model.isOffline(accountId: accountId)
        guard offline || node.kind == .account else { return [] }
        let name = (try? model.store.account(id: accountId))?.name ?? node.title
        let take = NSMenuItem(
            title: "Take “\(name)” \(offline ? "Online" : "Offline")",
            action: offline ? #selector(takeOnlineClicked(_:)) : #selector(takeOfflineClicked(_:)), keyEquivalent: "")
        take.target = self
        take.representedObject = accountId
        guard !offline, let warning = node.warning else { return [take] }
        let line = NSMenuItem(title: warning.split(separator: "\n").first.map(String.init) ?? warning, action: nil, keyEquivalent: "")
        line.isEnabled = false
        return [take, line]
    }

    @objc private func takeOfflineClicked(_ sender: NSMenuItem) {
        guard let accountId = sender.representedObject as? String else { return }
        model.takeOffline(accountId: accountId)
    }

    /// Take Online; for a Gmail account Google refused (or dropped) the sign-in of, Google's sign-in in
    /// the browser, where only a failure has more to say (cancelling leaves it offline).
    @objc private func takeOnlineClicked(_ sender: NSMenuItem) {
        guard let accountId = sender.representedObject as? String else { return }
        Task {
            do {
                try await model.takeOnline(accountId: accountId)
                NSApp.activate(ignoringOtherApps: true)  // back from the browser, if it went there
            } catch GoogleOAuthError.cancelled {
                NSApp.activate(ignoringOtherApps: true)
            } catch {
                NSApp.activate(ignoringOtherApps: true)
                guard let window = view.window else { return }
                let alert = NSAlert()
                alert.messageText = "Couldn’t sign in again."
                alert.informativeText = AppModel.describe(error)
                alert.beginSheetModal(for: window, completionHandler: nil)
            }
        }
    }

    // MARK: Mark All Read, Empty

    /// MailMate's group for a mailbox's messages: Mark All Messages as Read (greyed out with nothing
    /// unread) and, for Deleted Messages, Empty "Deleted Messages"….
    private func messageItems(_ node: SidebarNode) -> [NSMenuItem] {
        guard let scope = node.scope else { return [] }
        let read = NSMenuItem(title: "Mark All Messages as Read", action: #selector(markAllReadClicked(_:)), keyEquivalent: "")
        read.target = self
        read.representedObject = node
        let unread: Int
        if let counted = (Self.main?.smartCounter ?? smartCounter)?.unreadCount(scope: scope) {
            unread = counted
        } else if node.badge > 0, DisplayedCounts.kind(for: node.key) == .unread {
            unread = node.badge
        } else {
            unread = (try? model.store.count(scope: scope, counting: .unread)) ?? 0
        }
        if unread == 0 { read.action = nil }
        return [read] + (emptyItem(node).map { [$0] } ?? [])
    }

    @objc private func markAllReadClicked(_ sender: NSMenuItem) {
        guard let scope = (sender.representedObject as? SidebarNode)?.scope else { return }
        model.markAllRead(scope)
    }

    /// Empty "Deleted Messages"…, for a Deleted Messages mailbox (unified, or an account's), greyed out
    /// when it's empty.
    private func emptyItem(_ node: SidebarNode) -> NSMenuItem? {
        let isTrash: Bool
        switch node.scope {
        case .role("trash")?: isTrash = true
        case .within(_, .role("trash"))?: isTrash = true
        default: isTrash = node.role == "trash"
        }
        guard isTrash, let scope = node.scope else { return nil }
        let item = NSMenuItem(title: "Empty “\(emptyName(node))”…", action: #selector(emptyClicked(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = node
        if ((try? model.store.count(scope: scope, counting: .all)) ?? 0) == 0 { item.action = nil }
        return item
    }

    /// The mailbox's own name, as MailMate names it: an account's row under Deleted Messages is that
    /// account's trash ("Deleted Items"), not the account.
    private func emptyName(_ node: SidebarNode) -> String {
        var scope = node.scope
        if case .within(_, let inner)? = scope { scope = inner }
        guard case .mailbox(let id)? = scope, let box = try? model.store.mailboxes().first(where: { $0.id == id }) else {
            return node.title
        }
        return box.name
    }

    @objc private func emptyClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, let scope = node.scope, let window = view.window else { return }
        let count = (try? model.store.count(scope: scope, counting: .all)) ?? 0
        guard count > 0 else { return }
        let alert = NSAlert()
        alert.messageText = "Erase the \(count == 1 ? "message" : "\(count) messages") in “\(emptyName(node))”?"
        alert.informativeText = "They’re deleted for good, on the server too. This can’t be undone."
        alert.addButton(withTitle: "Erase")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.model.emptyMailbox(scope)
        }
    }

    // MARK: Displayed Count

    /// MailMate's Displayed Count submenu: Inherit, No Count, the counts, and Include Submailboxes.
    private func countMenu(for node: SidebarNode) -> NSMenu {
        let menu = NSMenu()
        let current = DisplayedCounts.kind(for: node.key)
        func add(_ title: String, _ kind: DisplayedCounts.Kind?) {
            let item = menu.addItem(withTitle: title, action: #selector(countChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = CountChoice(key: node.key, kind: kind)
            item.state = kind == current ? .on : .off
        }
        add("Inherit", nil)
        add(DisplayedCounts.Kind.none.title, DisplayedCounts.Kind.none)
        menu.addItem(.separator())
        for kind in DisplayedCounts.Kind.allCases where kind != .none { add(kind.title, kind) }
        menu.addItem(.separator())
        let include = menu.addItem(withTitle: "Include Submailboxes", action: #selector(toggleIncludeSubmailboxes(_:)), keyEquivalent: "")
        include.target = self
        include.representedObject = node.key
        include.state = includesSubmailboxes(node) ? .on : .off
        return menu
    }

    private final class CountChoice: NSObject {
        let key: String
        let kind: DisplayedCounts.Kind?
        init(key: String, kind: DisplayedCounts.Kind?) {
            self.key = key
            self.kind = kind
        }
    }

    /// Include Submailboxes for a node: its own choice, else the nearest one above it.
    private func includesSubmailboxes(_ node: SidebarNode) -> Bool {
        for n in [node] + ancestors(of: node).reversed() {
            if let on = DisplayedCounts.includesSubmailboxes(n.key) { return on }
        }
        return false
    }

    @objc private func countChosen(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? CountChoice else { return }
        DisplayedCounts.set(choice.kind, for: choice.key)
        rebuild()
    }

    @objc private func toggleIncludeSubmailboxes(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let node = Self.node(withKey: key, in: roots) else { return }
        DisplayedCounts.setIncludesSubmailboxes(!includesSubmailboxes(node), for: key)
        rebuild()
    }

    // MARK: Color

    /// MailMate's Color submenu: Accent, Text, Multicolor and Custom…, then the system colors under
    /// their heading, the chosen one checked.
    private func colorMenu(for node: SidebarNode) -> NSMenu {
        let menu = NSMenu()
        let current = MailboxColors.color(for: node.key) ?? .accent
        func add(_ title: String, _ image: NSImage, _ color: MailboxColor?, indented: Bool = false) {
            let item = menu.addItem(withTitle: title, action: #selector(colorChosen(_:)), keyEquivalent: "")
            item.target = self
            item.image = image
            item.representedObject = ColorChoice(key: node.key, color: color)
            item.indentationLevel = indented ? 1 : 0
            if let color, color == current { item.state = .on }
            if case .custom = current, case .custom = color ?? .accent { item.state = .on }
        }
        add("Accent Color", MailboxColors.swatch { .controlAccentColor }, .accent)
        add("Text Color", MailboxColors.swatch { .labelColor }, .text)
        add("Multicolor", MailboxColors.multicolorSwatch, .multicolor)
        add("Custom…", MailboxColors.customSwatch, nil)
        menu.addItem(.separator())
        menu.addItem(.mmjSectionHeader(title: "System Colors"))
        for (name, title) in MailboxColor.systemColors {
            add(title, MailboxColors.swatch { MailboxColor.systemColor(name) ?? .gray }, .system(name), indented: true)
        }
        menu.addItem(.separator())
        let inList = menu.addItem(withTitle: "Use Color in Message List", action: #selector(toggleColorInList(_:)), keyEquivalent: "")
        inList.target = self
        inList.representedObject = node.key
        inList.state = MailboxColors.usesColorInList(node.key) ? .on : .off
        // As in MailMate: not for the accent color (the default), which the selection already uses.
        let chosen = MailboxColors.color(for: node.key)
        if chosen == nil || chosen == .accent { inList.action = nil }
        return menu
    }

    private final class ColorChoice: NSObject {
        let key: String
        /// nil: Custom…, which asks.
        let color: MailboxColor?
        init(key: String, color: MailboxColor?) {
            self.key = key
            self.color = color
        }
    }

    /// Messages in the mailbox show their text in its color.
    @objc private func toggleColorInList(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        MailboxColors.setUsesColorInList(!MailboxColors.usesColorInList(key), for: key)
    }

    /// The mailbox whose color the color panel is choosing (Custom…).
    private var customColorKey: String?

    @objc private func colorChosen(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? ColorChoice else { return }
        if let color = choice.color { return MailboxColors.set(color, for: choice.key) }
        customColorKey = choice.key
        let panel = NSColorPanel.shared
        panel.showsAlpha = false
        if case .custom(let color)? = MailboxColors.color(for: choice.key) { panel.color = color }
        panel.setTarget(self)
        panel.setAction(#selector(customColorChanged(_:)))
        panel.orderFront(nil)
    }

    private var pendingCustomColorTask: Task<Void, Never>?

    @objc private func customColorChanged(_ panel: NSColorPanel) {
        guard let key = customColorKey else { return }
        let color = panel.color
        pendingCustomColorTask?.cancel()
        pendingCustomColorTask = Task { @MainActor in
            try? await Task.mmjSleep(for: .milliseconds(50))
            guard !Task.isCancelled else { return }
            MailboxColors.set(.custom(color), for: key)
        }
    }

    // MARK: Symbol

    /// MailMate's Symbol submenu: Default (the mailbox's own symbol) and Custom…, then its choices.
    /// Default is checked while nothing was chosen, and so is the choice showing (Custom… for one from
    /// the Symbols panel).
    private func symbolMenu(for node: SidebarNode) -> NSMenu {
        let menu = NSMenu()
        let chosen = MailboxSymbols.symbol(for: node.key)
        let showing = chosen ?? node.symbol
        func add(_ title: String, _ symbol: String, _ choice: String?, on: Bool) {
            let item = menu.addItem(withTitle: title, action: #selector(symbolChosen(_:)), keyEquivalent: "")
            item.target = self
            item.image = MailboxSymbols.menuImage(symbol)
            item.representedObject = SymbolChoice(node: node, symbol: choice)
            item.state = on ? .on : .off
        }
        add("Default", node.symbol, nil, on: chosen == nil)
        let custom = menu.addItem(withTitle: "Custom…", action: #selector(customSymbolClicked(_:)), keyEquivalent: "")
        custom.target = self
        // A symbol chosen in the Symbols panel shows (and is checked) here, as in MailMate.
        let isCustom = chosen.map { symbol in !MailboxSymbols.presets.contains { $0.symbol == symbol } } ?? false
        custom.image = MailboxSymbols.menuImage(isCustom ? showing : "questionmark.square.dashed")
        custom.state = isCustom ? .on : .off
        custom.representedObject = node
        menu.addItem(.separator())
        for (title, symbol) in MailboxSymbols.presets {
            add(title, symbol, symbol, on: symbol == showing)
        }
        return menu
    }

    private final class SymbolChoice: NSObject {
        let node: SidebarNode
        /// nil: Default.
        let symbol: String?
        init(node: SidebarNode, symbol: String?) {
            self.node = node
            self.symbol = symbol
        }
    }

    @objc private func symbolChosen(_ sender: NSMenuItem) {
        guard let choice = sender.representedObject as? SymbolChoice else { return }
        MailboxSymbols.set(choice.symbol, for: choice.node.key)
    }

    @objc private func customSymbolClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode else { return }
        SymbolPanel.show(key: node.key, defaultSymbol: node.symbol)
    }

    @objc private func editMailboxClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode else { return }
        editMailbox(node)
    }

    /// A double-click on a unified mailbox edits it, on an account its settings, as in MailMate.
    @objc private func rowDoubleClicked(_ sender: NSOutlineView) {
        guard let node = outline.item(atRow: outline.clickedRow) as? SidebarNode else { return }
        if node.kind == .account, let id = node.accountId { return onEditAccount?(id) ?? () }
        editMailbox(node)
    }

    @objc private func editAccountClicked(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { onEditAccount?(id) }
    }

    /// Opens MailMate's mailbox editor on a unified or smart mailbox (not from the editor's own sidebar).
    private func editMailbox(_ node: SidebarNode) {
        guard node.kind == .unified || node.kind == .smart, !isInEditor else { return }
        MailboxEditorWindowController.show(key: node.key, model: model, over: view.window)
    }

    private var isInEditor: Bool { view.window?.windowController is MailboxEditorWindowController }

    // MARK: Smart mailboxes

    @objc private func openInNewTabClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode else { return }
        onOpenInViewer?(node, true)
    }

    @objc private func openInNewWindowClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode else { return }
        onOpenInViewer?(node, false)
    }

    @objc private func newSmartMailboxClicked(_ sender: NSMenuItem) {
        newSmartMailbox(inside: sender.representedObject as? SidebarNode)
    }

    /// MailMate's New Smart Mailbox: "Untitled", inside the given smart mailbox (else at the top level),
    /// selected, with its editor open at once.
    /// On a special mailbox (MailMate's New Smart Mailbox on All Messages) it goes inside that one,
    /// starting from its messages.
    /// On a source it starts from that source's messages, under Any.
    /// The editor opens on Mailboxes when the new one starts from a mailbox's messages, else on Conditions.
    /// One made inside a mailbox takes its color. None goes inside a generated submailbox, which comes and
    /// goes with the mail.
    func newSmartMailbox(inside node: SidebarNode?) {
        if node?.isGenerated == true { return }
        var parentId: Int64?, parentKey: String?
        if case .smart(let id)? = node?.scope { parentId = id }
        if node?.kind == .unified { parentKey = node?.scope?.key }
        // From a source: a top-level smart mailbox taking that source's messages.
        let sources = node?.kind == .account ? node?.scope.map { [$0.key] } : nil
        // Creating it reloads the sidebars (the store change), so the new row is already in.
        guard let id = model.createSmartMailbox(name: "Untitled", parentId: parentId, parentKey: parentKey, sources: sources) else { return }
        if let parent = node, parent.kind == .smart || parent.kind == .unified, let fresh = find(parent.key, in: roots) {
            outline.expandItem(fresh)
        }
        let key = "smart.\(id)"
        // Made inside a mailbox, it takes that one's color.
        if parentId != nil || parentKey != nil, let parent = node, let color = MailboxColors.color(for: parent.key) {
            MailboxColors.set(color, for: key)
        }
        guard select(key: key) else { return }
        let startsFromMailbox = parentId != nil || parentKey != nil || sources != nil
        MailboxEditorWindowController.show(key: key, model: model, over: view.window, tab: startsFromMailbox ? .mailboxes : .conditions)
    }

    #if DEBUG
        func debugNewSmartMailbox(inside key: String) { newSmartMailbox(inside: find(key, in: roots)) }

        /// New Mailbox in `key`'s row, as its menu item does (its name then waits to be edited).
        func debugNewMailbox(in key: String) {
            guard let node = find(key, in: roots) else { return NSLog("MMJ new mailbox: no row \(key)") }
            newMailbox(in: node)
        }

        /// Starts renaming `key`'s row, as Rename does.
        func debugRename(_ key: String) {
            if !beginRename(key: key, thenEdit: false) { NSLog("MMJ rename: can't rename \(key)") }
        }

        /// Mailbox Type on `key`'s row: logs its submenu (✓ by the checked one), then chooses `title` in it.
        func debugMailboxType(_ key: String, choose title: String?) {
            guard let node = find(key, in: roots), let item = mailboxTypeItem(node) else { return NSLog("MMJ type: none for \(key)") }
            let choices = item.submenu?.items ?? []
            let marks: [NSControl.StateValue: String] = [.on: "✓", .mixed: "–"]
            NSLog("MMJ type of \(node.title): \(choices.map { (marks[$0.state] ?? "") + $0.title }.joined(separator: " | "))")
            if let title, let choice = choices.first(where: { $0.title == title }) { mailboxTypeChosen(choice) }
        }

        /// Delete Mailbox on `key`'s row, as its menu item does (the alert asking first).
        func debugAskDeleteMailbox(_ key: String) {
            let item = NSMenuItem()
            item.representedObject = find(key, in: roots)
            deleteMailboxClicked(item)
        }

        /// Delete Mailbox on `key`'s row, as the alert's Delete does; logs what the alert says.
        func debugDeleteMailbox(_ key: String) {
            guard let node = find(key, in: roots), canDelete(node), case .mailbox(let id)? = node.scope else {
                return NSLog("MMJ delete: can't delete \(key)")
            }
            NSLog("MMJ delete: “\(node.title)”: \(model.deletionSummary(mailboxId: id))")
            deleteMailbox(node)
        }

        /// The name being edited: `name` typed over it, then Return; nil: Escape. Logs what was edited.
        func debugFinishRename(_ name: String?) {
            guard let renaming, let node = find(renaming.key, in: roots), case let row = outline.row(forItem: node), row >= 0,
                let field = (outline.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarCell)?.textField,
                let editor = field.currentEditor() as? NSTextView
            else { return NSLog("MMJ rename: not editing") }
            NSLog("MMJ rename: editing \(renaming.key), field \"\(editor.string)\" selected \(editor.selectedRange())")
            guard let name else { return editor.doCommand(by: #selector(NSResponder.cancelOperation(_:))) }
            editor.insertText(name, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length))
            editor.insertNewline(nil)
        }

        /// Selects the first row titled `title`, as a click does.
        func debugSelect(title: String) {
            func first(_ nodes: [SidebarNode]) -> SidebarNode? {
                for n in nodes { if n.title == title { return n }; if let hit = first(n.children) { return hit } }
                return nil
            }
            guard let node = first(roots) else { return NSLog("MMJ select: no row titled \(title)") }
            select(key: node.key)
        }

        /// The rows inside `key`, indented by level, each with its key (and "[shown]" when it's in view).
        func debugRows(under key: String) -> String {
            guard let node = find(key, in: roots) else { return "no row \(key)" }
            var lines: [String] = []
            func walk(_ nodes: [SidebarNode], _ depth: Int) {
                for n in nodes {
                    let row = outline.row(forItem: n)
                    let shown = row >= 0 && outline.visibleRect.intersects(outline.rect(ofRow: row))
                    lines.append(String(repeating: "  ", count: depth) + "\(n.title) <\(n.key)>\(shown ? " [shown]" : "")")
                    walk(n.children, depth + 1)
                }
            }
            walk(node.children, 0)
            return lines.joined(separator: "\n")
        }

        /// Logs the Symbol submenu for `key` ([x] when checked) and writes its first items' icons, side
        /// by side, to `path`.
        /// Opens the mailbox's Color menu, captures its window as the screen shows it, then closes it.
        func debugCaptureColorMenu(key: String, path: String) {
            guard let node = find(key, in: roots) else { return NSLog("MMJ color menu: no \(key)") }
            debugCapture(colorMenu(for: node), path: path)
        }

        /// Opens `menu` in the window and captures it, as it shows on screen, to `path`.
        private func debugCapture(_ menu: NSMenu, path: String) {
            guard let window = view.window else { return }
            nonisolated(unsafe) let capturedMenu = menu
            let timer = Timer(timeInterval: 0.8, repeats: false) { _ in
                let pid = ProcessInfo.processInfo.processIdentifier
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
                if let id = windows.first(where: {
                    ($0[kCGWindowOwnerPID as String] as? pid_t) == pid && ($0[kCGWindowLayer as String] as? Int) == Int(CGWindowLevelForKey(.popUpMenuWindow))
                })?[kCGWindowNumber as String] as? Int {
                    let capture = Process()
                    capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-o", "-l\(id)", path]
                    try? capture.run()
                    capture.waitUntilExit()
                }
                MainActor.assumeIsolated { capturedMenu.cancelTracking() }
            }
            RunLoop.main.add(timer, forMode: .common)
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            menu.popUp(positioning: nil, at: NSPoint(x: 40, y: 200), in: window.contentView)
        }

        func debugSymbolMenu(key: String, path: String) {
            guard let node = find(key, in: roots) else { return NSLog("MMJ symbol menu: no \(key)") }
            let menu = symbolMenu(for: node)
            let items = menu.items.filter { !$0.isSeparatorItem }
            NSLog("MMJ symbol menu: " + items.map { ($0.state == .on ? "[x] " : "") + $0.title }.joined(separator: ", "))
            debugCapture(menu, path: path)
        }
    #endif

    /// MailMate's Duplicate Mailbox: a copy right after it (see `MailStore.duplicateSmartMailbox`), with
    /// its color, selected with its name ready to edit.
    @objc private func duplicateClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode else { return }
        duplicate(node)
    }

    func duplicate(_ node: SidebarNode) {
        guard case .smart(let id)? = node.scope, let copy = try? model.store.duplicateSmartMailbox(id: id) else { return }
        MailboxSettings.forgetSmartMailbox(copy)  // one deleted earlier may have had its id
        let key = "smart.\(copy)"
        // Looks and counts as the original does: color, symbol, displayed count.
        if let color = MailboxColors.color(for: node.key) { MailboxColors.set(color, for: key) }
        if MailboxColors.usesColorInList(node.key) { MailboxColors.setUsesColorInList(true, for: key) }
        if let symbol = MailboxSymbols.symbol(for: node.key) { MailboxSymbols.set(symbol, for: key) }
        if let kind = DisplayedCounts.kind(for: node.key) { DisplayedCounts.set(kind, for: key) }
        if let include = DisplayedCounts.includesSubmailboxes(node.key) { DisplayedCounts.setIncludesSubmailboxes(include, for: key) }
        // Right after the original in the Mailboxes section's dragged order, too.
        var order = UserDefaults.standard.stringArray(forKey: Self.orderDefaultsKey) ?? []
        if let at = order.firstIndex(of: node.key) {
            order.insert(key, at: at + 1)
            UserDefaults.standard.set(order, forKey: Self.orderDefaultsKey)
        }
        rebuild()
        if select(key: key) { beginRename(key: key, thenEdit: false) }
    }

    /// An account, and its mailboxes, except system mailboxes of Gmail, Yahoo, or AOL (none of them
    /// nests folders inside system mailboxes) and one a Submailboxes tab makes.
    private func canHoldMailboxes(_ node: SidebarNode) -> Bool {
        if node.kind == .account { return true }
        guard isServerMailbox(node), let accountId = node.accountId else { return false }
        if node.role == nil { return true }
        let account = try? model.store.account(id: accountId)
        return account?.isGmail != true && account?.isYahoo != true && account?.isAOL != true
    }

    /// A mailbox of an account's server (not one a Submailboxes tab makes).
    private func isServerMailbox(_ node: SidebarNode) -> Bool {
        guard node.key.hasPrefix("mailbox."), case .mailbox? = node.scope else { return false }
        return !node.isGenerated && node.accountId != nil
    }

    /// MailMate's Mailbox Type ▸ None, Drafts, Sent Messages, ..., for JMAP and generic IMAP accounts
    /// (Gmail, Yahoo, AOL, Outlook, and iCloud have fixed provider-assigned special folders), with the
    /// active role checked. None for Inbox; greyed out while the account is offline, and while its server makes it.
    private func mailboxTypeItem(_ node: SidebarNode) -> NSMenuItem? {
        guard isServerMailbox(node), node.role != "inbox", let accountId = node.accountId,
            let account = try? model.store.account(id: accountId),
            account.isJMAP || (account.isIMAP && !account.isYahoo && !account.isAOL && !account.isICloud && !account.isOutlook && !account.isYandex)
        else { return nil }
        let item = NSMenuItem(title: "Mailbox Type", action: nil, keyEquivalent: "")
        guard !node.key.contains(MailStore.pendingMailboxPrefix), !model.isOffline(accountId: accountId) else { return item }
        let inferred = if case .mailbox(let id)? = node.scope {
            (try? model.store.mailboxes())?.first { $0.id == id }?.roleInferred == true
        } else { false }
        let menu = NSMenu()
        for (index, type) in AppModel.mailboxTypes.enumerated() {
            let choice = NSMenuItem(title: type.title, action: #selector(mailboxTypeChosen(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = node
            choice.tag = index
            choice.state = node.role == type.role ? (inferred ? .mixed : .on) : .off
            if inferred, node.role == type.role {
                choice.toolTip = "Used as \(type.title) for its name. Choose it to make it the server’s \(type.title) mailbox too."
            }
            menu.addItem(choice)
        }
        item.submenu = menu
        return item
    }

    @objc private func mailboxTypeChosen(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, case .mailbox(let id)? = node.scope,
            AppModel.mailboxTypes.indices.contains(sender.tag)
        else { return }
        model.setMailboxRole(id: id, to: AppModel.mailboxTypes[sender.tag].role)
    }

    /// One of the user's own server mailboxes (not Inbox, Sent and the like), while its account is online
    /// and once its server has made it.
    private func canDelete(_ node: SidebarNode) -> Bool {
        guard isServerMailbox(node), node.role == nil, let accountId = node.accountId else { return false }
        return !node.key.contains(MailStore.pendingMailboxPrefix) && !model.isOffline(accountId: accountId)
    }

    @objc private func deleteMailboxClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, canDelete(node), case .mailbox(let id)? = node.scope,
            let window = view.window
        else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(node.title)” permanently?"
        alert.informativeText = model.deletionSummary(mailboxId: id)
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.deleteMailbox(node)
        }
    }

    /// Deletes a server mailbox (see `AppModel.deleteMailbox`); shown, or one inside it, its parent's row
    /// is shown instead.
    private func deleteMailbox(_ node: SidebarNode) {
        guard case .mailbox(let id)? = node.scope else { return }
        if let selected = selectedNode, selected === node || ancestors(of: selected).contains(where: { $0 === node }),
            let parent = ancestors(of: node).last(where: { $0.kind != .header })
        {
            select(key: parent.key)
        }
        model.deleteMailbox(id: id)
    }

    @objc private func newMailboxClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode else { return }
        newMailbox(in: node)
    }

    /// MailMate's New Mailbox: "Untitled" in the account or mailbox, here at once (see
    /// `AppModel.addMailbox`), selected with its name ready to edit, the rows above it opened (and kept
    /// open, as a click on their triangles keeps them). Its server makes it once it's named.
    func newMailbox(in node: SidebarNode) {
        guard let accountId = node.accountId else { return }
        let parentId: Int64? = if case .mailbox(let id)? = node.scope { id } else { nil }
        if renaming != nil { view.window?.makeFirstResponder(outline) }  // a name being edited is done first
        #if DEBUG
            let started = MonotonicClock.now
        #endif
        guard let made = model.addMailbox(accountId: accountId, inside: parentId) else { return }
        // Once the rows are rebuilt with it (the store change).
        DispatchQueue.main.async { [weak self] in
            let key = "mailbox.\(accountId).\(made.remoteId)"
            guard let self, let row = find(key, in: roots) else { return }
            for ancestor in ancestors(of: row) where ancestor.kind != .header { outline.expandItem(ancestor) }
            unnamed = key
            guard select(key: key), beginRename(key: key, thenEdit: false) else {
                unnamed = nil
                return model.createOnServer(mailboxId: made.id, named: made.name)
            }
            #if DEBUG
                NSLog("MMJ new mailbox: \(made.name) being named after \(started.duration(to: .now))")
            #endif
        }
    }

    /// The new mailbox whose name is being edited: its server makes it once that's done (see `newMailbox`).
    private var unnamed: String?

    @objc private func renameClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode else { return }
        beginRename(key: node.key, thenEdit: false)
    }

    private var renaming: (key: String, thenEdit: Bool)?
    private var reloadAfterRename = false

    /// Smart mailboxes, accounts and an account's folders can be renamed (not unified mailboxes, Inbox or
    /// Gmail's own mailboxes: it renames labels only). A folder's server renames it, so not while its
    /// account is offline, nor while the server makes it.
    private func canRename(_ node: SidebarNode) -> Bool {
        if node.kind == .smart || node.kind == .account { return true }
        guard isServerMailbox(node), !hasFixedName(node), let accountId = node.accountId else { return false }
        return !node.key.contains(MailStore.pendingMailboxPrefix) && !model.isOffline(accountId: accountId)
    }

    /// A server mailbox that can't be renamed: Inbox, and Gmail's, Yahoo's, AOL's, Outlook's, or iCloud's system mailboxes.
    private func hasFixedName(_ node: SidebarNode) -> Bool {
        guard let role = node.role else { return false }
        if role == "inbox" { return true }
        let account = node.accountId.flatMap { try? model.store.account(id: $0) }
        return account?.isGmail == true || account?.isYahoo == true || account?.isAOL == true
            || account?.isICloud == true || account?.isOutlook == true || account?.isYandex == true
    }

    /// Edits a smart mailbox's, account's or folder's name in its row; false if the row isn't shown.
    @discardableResult
    private func beginRename(key: String, thenEdit: Bool) -> Bool {
        guard let node = find(key, in: roots) else { return false }
        let row = outline.row(forItem: node)
        guard row >= 0, let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCell else { return false }
        let field = cell.beginEditing()
        renaming = (key, thenEdit)
        field.stringValue = node.title  // without " (offline)"
        field.textColor = .textColor
        field.isEditable = true
        field.delegate = self
        view.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        return true
    }

    /// Escape cancels the rename, keeping the old name.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard renaming != nil, selector == #selector(NSResponder.cancelOperation(_:)) else { return false }
        if let node = renaming.flatMap({ find($0.key, in: roots) }) { (control as? NSTextField)?.stringValue = node.title }
        view.window?.makeFirstResponder(outline)
        return true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let field = obj.object as? NSTextField, let renaming else { return }
        self.renaming = nil
        defer {
            if reloadAfterRename {
                reloadAfterRename = false
                rebuild()
            }
        }
        field.isEditable = false
        let cell = field.superview as? SidebarCell
        guard let node = find(renaming.key, in: roots) else { return cell?.endEditing() ?? () }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let movement = (obj.userInfo?["NSTextMovement"] as? Int).flatMap(NSTextMovement.init(rawValue:))
        if renaming.key == unnamed, case .mailbox(let id)? = node.scope {
            // A new mailbox: made on its server now, as named ("Untitled" left as it is, or after Escape).
            unnamed = nil
            if !name.isEmpty, name != node.title, movement != .cancel {
                node.title = name
                onRename?(node)
            }
            model.createOnServer(mailboxId: id, named: node.title)
        } else if !name.isEmpty, name != node.title, movement != .cancel {
            node.title = name
            switch node.scope {
            case .smart(let id)?: model.updateSmartMailbox(id: id, name: name)
            case .mailbox(let id)?: model.renameMailbox(id: id, to: name)
            case .account(let id)?: model.renameAccount(id: id, to: name)
            default: break
            }
            onRename?(node)
        }
        // The field goes; the name is drawn as shown, " (offline)" and all.
        cell?.endEditing()
        cell?.configure(node, plain: !showsStatus)
        // Return (or Escape) hands the keyboard back to the sidebar; Return after New Smart Mailbox goes on
        // to its editor. Ending the edit by clicking elsewhere stays where the click was.
        if movement == .return || movement == .cancel {
            view.window?.makeFirstResponder(outline)
            if renaming.thenEdit, movement == .return { editMailbox(node) }
        }
    }

    @objc private func deleteSmartClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, case .smart(let id)? = node.scope, let window = view.window
        else { return }
        let alert = NSAlert()
        alert.messageText = "Delete “\(node.title)”?"
        alert.informativeText = node.children.contains { $0.kind == .smart }
            ? "The smart mailboxes inside it are deleted too. No messages are deleted."
            : "No messages are deleted."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons[0].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.model.deleteSmartMailbox(id: id)
        }
    }

    /// The accounts a mailbox's mail comes from, for Mailbox › Synchronize: its own account, or the ones a
    /// smart mailbox's list brings in by name; nil for all of them (a unified mailbox, or a smart mailbox
    /// whose list names no account, such as one built on Inbox).
    func sourceAccounts(of node: SidebarNode) -> Set<String>? {
        let mailboxAccounts = Dictionary(((try? model.store.mailboxes()) ?? []).map { ($0.id, $0.accountId) }, uniquingKeysWith: { a, _ in a })
        let smart = Dictionary(((try? model.store.smartMailboxes()) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func accounts(_ scope: MessageScope?, visited: Set<Int64>) -> Set<String>? {
            switch scope?.base {
            case .account(let account)?, .allInAccount(let account)?, .flaggedInAccount(let account)?,
                .smartAccount(_, let account)?, .smartAccountValue(_, let account, _, _)?:
                return [account]
            case .mailbox(let box)?, .flaggedInMailbox(let box)?:
                return mailboxAccounts[box].map { [$0] } ?? []
            case .value(let scope, _, _)?:
                return accounts(scope, visited: visited)
            case let scope? where scope.smartID != nil:
                let id = scope.smartID!
                guard !visited.contains(id), let record = smart[id] else { return nil }
                return record.definition.sources.namedAccounts { key in
                    accounts(MessageScope(key: key), visited: visited.union([id]))
                }
            default:
                return nil  // names no account (Inbox, All Messages)
            }
        }
        if let account = node.accountId { return [account] }
        guard let found = accounts(node.scope, visited: []), !found.isEmpty else { return nil }
        return found
    }

    @objc private func removeClicked(_ sender: NSMenuItem) {
        guard let node = sender.representedObject as? SidebarNode, let id = node.accountId else { return }
        // MailMate's: a panel of its own with the app's icon, Remove the default button.
        let kind = (try? model.store.account(id: id))?.displayKind ?? "JMAP"
        if Self.removeAccountAlert(name: node.title, kind: kind).runModal() == .alertFirstButtonReturn {
            model.removeAccount(id: id)
        }
    }

    /// `kind` names the account's type as MailMate's alert does ("the IMAP account"): JMAP or Gmail.
    static func removeAccountAlert(name: String, kind: String = "JMAP") -> NSAlert {
        let alert = NSAlert()
        alert.messageText = "Remove Account?"
        alert.informativeText = """
            You are about to remove the \(kind) account “\(name)”. Are you sure you want to do that?

            Messages on the server are not going to be affected.
            """
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        return alert
    }
}

/// Icon, title, and an unread-count capsule.
final class SidebarCell: NSTableCellView {
    /// The name and the unread count, drawn: a label and a badge view each row had AppKit restyle every
    /// name whenever a window's focus changed (each tab switch, in both windows), and the names were set
    /// again then besides, to keep them solid.
    private let text = SidebarCellText()
    /// Shown instead of the badge while the account syncs or downloads, as in MailMate (made when needed).
    private var spinner: NSProgressIndicator?
    /// While renaming: the field's place, as the name's label had it.
    private var editLeading: NSLayoutConstraint?
    private var editTrailing: NSLayoutConstraint?

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        text.frame = bounds
        text.autoresizingMask = [.width, .height]
        addSubview(text)
        // At the symbol's own size, centred on an 18 pt column, as MailMate draws them: shrunk to fit the
        // column, the wider ones (person.2 is 22 pt with its margins, folder and tray 19) came out up to a
        // fifth smaller than MailMate's, and soft.
        let image = NSImageView()
        image.imageScaling = .scaleNone
        image.translatesAutoresizingMaskIntoConstraints = false
        addSubview(image)
        imageView = image
        NSLayoutConstraint.activate([
            image.centerXAnchor.constraint(equalTo: leadingAnchor, constant: 2 + 18 / 2),
            image.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The name in the selection's text colour on a highlighted row (white on the accent in light mode).
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { if backgroundStyle != oldValue { text.needsDisplay = true } }
    }

    private var isOffline = false

    private static let warningIcon = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Sync error")

    /// What the icon was last made from. Rows are configured again with every sync status change (in
    /// every viewer), and a new image is drawn again: the same icon keeps the image it has.
    private struct IconSource: Equatable {
        let key: String, symbol: String, chosen: String?, color: MailboxColor?, offline: Bool, warning: Bool
    }
    private var iconSource: IconSource?

    /// `plain`: icon and name only (the mailbox editor's sidebar).
    func configure(_ node: SidebarNode, plain: Bool = false) {
        isOffline = node.isOffline && !plain
        if let warning = node.warning, !plain {
            let source = IconSource(key: node.key, symbol: "", chosen: nil, color: nil, offline: false, warning: true)
            if source != iconSource {
                iconSource = source
                imageView?.image = Self.warningIcon
                imageView?.contentTintColor = .systemOrange
            }
            toolTip = warning
        } else {
            let source = IconSource(
                key: node.key, symbol: node.symbol, chosen: MailboxSymbols.symbol(for: node.key),
                color: MailboxColors.color(for: node.key), offline: isOffline, warning: false)
            if let imageView, source != iconSource || imageView.image == nil {
                iconSource = source
                MailboxColors.style(imageView, key: node.key, symbol: node.symbol)
                // Its icon too, drawn in (a tint turns white on a selected row).
                if isOffline, let image = imageView.image {
                    imageView.image = MailboxColors.tinted(image, .systemRed)
                    imageView.contentTintColor = nil
                }
            }
            toolTip = plain ? nil : node.offlineReason ?? node.info
        }
        // The title after the icon, or in its place on a row without one (a generated submailbox's): MailMate
        // puts that title 11 pt right of its parent's icon, where the child's icon would be (measured at 1x).
        let count = plain ? 0 : node.badge
        text.look = SidebarCellText.Look(
            title: isOffline ? node.title + " (offline)" : node.title,
            // A long name gives way in the middle, so " (offline)" still shows.
            offline: isOffline,
            titleX: imageView?.image != nil ? 2 + 18 + 5 : 2,
            count: count,
            showsBadge: count != 0 && !(node.isBusy && !plain))  // a busy row shows its spinner instead
        setAccessibilityLabel(text.look.title)
        editLeading?.constant = text.look.titleX
        editTrailing?.constant = -(6 + text.look.badgeWidth + 6)
        if node.isBusy, !plain {
            let spinner = self.spinner ?? makeSpinner()
            spinner.startAnimation(nil)
        } else if let spinner {
            spinner.stopAnimation(nil)
            spinner.removeFromSuperview()
            self.spinner = nil
        }
    }

    private func makeSpinner() -> NSProgressIndicator {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        NSLayoutConstraint.activate([
            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.widthAnchor.constraint(equalToConstant: 14),
            spinner.heightAnchor.constraint(equalToConstant: 14),
        ])
        self.spinner = spinner
        return spinner
    }

    /// A field to rename the row in, where the name is (its `textField` until `endEditing`), laid out as
    /// the name's label was: after the icon, up to 6 pt before the badge.
    func beginEditing() -> NSTextField {
        if let field = textField { return field }
        let field = SolidLabel(labelWithString: "")
        field.textColor = .textColor
        field.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        let leading = field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: text.look.titleX)
        let trailing = field.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -(6 + text.look.badgeWidth + 6))
        NSLayoutConstraint.activate([leading, trailing, field.centerYAnchor.constraint(equalTo: centerYAnchor)])
        (editLeading, editTrailing) = (leading, trailing)
        textField = field
        text.editing = true
        return field
    }

    /// The rename is over: the field goes, and the name is drawn again.
    func endEditing() {
        textField?.removeFromSuperview()
        textField = nil
        (editLeading, editTrailing) = (nil, nil)
        text.editing = false
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        if textField?.currentEditor() == nil { endEditing() }
    }

    /// A dragged row's image: its icon, and its name (no badge), as the label gave it.
    override var draggingImageComponents: [NSDraggingImageComponent] {
        var components = super.draggingImageComponents
        if textField == nil, let label = text.titleImage() {
            let component = NSDraggingImageComponent(key: .label)
            component.contents = label.image
            component.frame = convert(label.frame, from: text)
            components.append(component)
        }
        return components
    }

    #if DEBUG
        /// The name as drawn, its color as it resolves here, and the cell's background style.
        var debugTitle: String {
            var drawn = ""
            effectiveAppearance.performAsCurrentDrawingAppearance {
                let c = text.titleColor.usingColorSpace(.sRGB)
                drawn = c.map { String(format: "%.0f,%.0f,%.0f", $0.redComponent * 255, $0.greenComponent * 255, $0.blueComponent * 255) } ?? "?"
            }
            return "\(text.look.title): \(drawn) bg \(backgroundStyle.rawValue)"
        }
    #endif
}

/// A sidebar row's name and unread count, drawn as their label and badge view drew them (in the same
/// frames, the label's own cell drawing the name), solid: not blended with the frosted sidebar.
final class SidebarCellText: NSView {
    struct Look: Equatable {
        var title = ""
        var offline = false
        /// Where the name lines up: after the icon, or in its place.
        var titleX: CGFloat = 2 + 18 + 5
        var count = 0
        var showsBadge = false

        /// The badge's width, which the name stays 6 pt clear of whether it shows or not (as the hidden
        /// badge view kept its place).
        @MainActor var badgeWidth: CGFloat { SidebarCellText.badgeWidth(count) }
    }

    var look = Look() {
        didSet {
            guard look != oldValue else { return }
            if look.count != oldValue.count || cachedBadgeText == nil {
                let text = Self.digits(look.count)
                let size = text.size()
                cachedBadgeText = text
                cachedBadgeTextSize = size
                cachedBadgeWidth = max(18, ceil(size.width) + 12)
            }
            needsDisplay = true
        }
    }
    private var cachedBadgeText: NSAttributedString?
    private var cachedBadgeTextSize: NSSize = .zero
    private var cachedBadgeWidth: CGFloat = 18
    /// While the name is being edited in a field over it.
    var editing = false { didSet { if editing != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }
    override var allowsVibrancy: Bool { false }
    /// Clicks go to the row, as they went past the label and the badge.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// A name's color: the text color's own values (white on dark, black on light), as a color of our own
    /// rather than the system's, which AppKit draws grey in the sidebar while the window is inactive
    /// (MailMate's names stay solid); red for an offline account, as in MailMate, selected or not.
    private static let solidTitle = NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .white : .black }

    private var cellStyle: NSView.BackgroundStyle { (superview as? NSTableCellView)?.backgroundStyle ?? .normal }

    var titleColor: NSColor {
        look.offline ? .systemRed : cellStyle == .emphasized ? .alternateSelectedControlTextColor : Self.solidTitle
    }

    override func draw(_ dirtyRect: NSRect) {
        if !editing { drawTitle(in: titleFrame) }
        if look.showsBadge { drawBadge(in: badgeFrame) }
    }

    // MARK: Name

    /// The label's own cell, as `NSTextField(labelWithString:)` makes it: the name drawn as it drew it.
    private static let label: NSTextFieldCell = {
        let field = NSTextField(labelWithString: "")
        return field.cell?.copy() as? NSTextFieldCell ?? NSTextFieldCell(textCell: "")
    }()
    private static let titleFont = NSFont.systemFont(ofSize: NSFont.systemFontSize)
    private static var cachedTitleHeight: CGFloat = 0

    /// The label's frame (2 pt past where the name lines up, on each side): as wide as the name, up to
    /// 6 pt before the badge; its own height, centred in the row.
    private var titleFrame: NSRect {
        let scale = window?.backingScaleFactor ?? 2
        if Self.cachedTitleHeight == 0 {
            let cell = Self.label
            cell.font = Self.titleFont
            cell.lineBreakMode = .byClipping
            cell.stringValue = "Xy"
            Self.cachedTitleHeight = (cell.cellSize.height * scale).rounded(.up) / scale
        }
        let x = look.titleX - 2
        let room = bounds.width - 6 - cachedBadgeWidth - 6 + 2 - x
        return backingAlignedRect(
            NSRect(x: x, y: (bounds.height - Self.cachedTitleHeight) / 2, width: max(0, room), height: Self.cachedTitleHeight),
            options: .alignAllEdgesNearest)
    }

    private func drawTitle(in frame: NSRect) {
        guard frame.width > 0 else { return }
        let cell = Self.label
        cell.font = Self.titleFont
        cell.textColor = titleColor
        cell.lineBreakMode = look.offline ? .byTruncatingMiddle : .byTruncatingTail
        cell.backgroundStyle = cellStyle
        cell.stringValue = look.title
        cell.draw(withFrame: frame, in: self)
    }

    /// The name alone, for a dragged row's image.
    func titleImage() -> (image: NSImage, frame: NSRect)? {
        let scale = window?.backingScaleFactor ?? 2
        let cell = Self.label
        cell.font = Self.titleFont
        cell.lineBreakMode = .byClipping
        cell.stringValue = look.title
        let fullWidth = (cell.cellSize.width * scale).rounded(.up) / scale
        var frame = titleFrame
        frame.size.width = min(frame.width, fullWidth)
        guard frame.width > 0 else { return nil }
        let image = NSImage(size: frame.size, flipped: true) { [self] rect in
            drawTitle(in: rect)
            return true
        }
        return (image, frame)
    }

    // MARK: Badge

    /// An unread-count capsule matching MailMate's pixel for pixel (fitted against a MailMate screenshot):
    /// SF 11 pt Bold digits, an 18 pt capsule 12 pt wider than the digits, translucent white fill and
    /// translucent black digits, so it looks right on both the sidebar and the selection color. 6 pt from
    /// the row's right edge, centred in it.
    private var badgeFrame: NSRect {
        NSRect(x: bounds.width - 6 - cachedBadgeWidth, y: (bounds.height - 18) / 2, width: cachedBadgeWidth, height: 18)
    }

    private static let badgeFont = NSFont.systemFont(ofSize: 11, weight: .bold)
    private static let badgeFill = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(white: 1, alpha: 0.33) : NSColor(white: 0, alpha: 0.18)
    }
    private static let badgeDigits = NSColor(white: 0, alpha: 0.75)

    private static func digits(_ count: Int) -> NSAttributedString {
        NSAttributedString(string: String(count), attributes: [.font: badgeFont, .foregroundColor: badgeDigits])
    }

    static func badgeWidth(_ count: Int) -> CGFloat { max(18, ceil(digits(count).size().width) + 12) }

    private func drawBadge(in frame: NSRect) {
        Self.badgeFill.setFill()
        NSBezierPath(roundedRect: frame, xRadius: frame.height / 2, yRadius: frame.height / 2).fill()
        let text = cachedBadgeText ?? Self.digits(look.count)
        let size = cachedBadgeText != nil ? cachedBadgeTextSize : text.size()
        text.draw(at: NSPoint(x: frame.minX + (frame.width - size.width) / 2, y: frame.minY + (frame.height - size.height) / 2))
    }
}

/// Sidebar selection in MailMate's shape (inset, rounded) and the app's own colors: the same
/// accent-based selection color as the message lists while focused, grey otherwise.
final class SidebarRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let rect = bounds.insetBy(dx: 10, dy: 0)
        (isEmphasized ? NSColor.selectedContentBackgroundColor : NSColor.unemphasizedSelectedContentBackgroundColor).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5).fill()
    }
}

/// The sidebar outline. Section headers are top-level rows (not group rows), so: no chevron on them
/// (they show Hide/Show instead), and the rows under them are drawn one level further left, where they
/// sat under group rows.
final class SidebarOutlineView: NSOutlineView {
    /// Return (or Enter) on the selected row: rename it, as in Finder.
    var onReturn: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76 { return onReturn() }
        super.keyDown(with: event)
    }

    private func isHeader(_ row: Int) -> Bool { (item(atRow: row) as? SidebarNode)?.kind == .header }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        if isHeader(row) { return .zero }
        var frame = super.frameOfOutlineCell(atRow: row)
        if level(forRow: row) > 0 { frame.origin.x -= indentationPerLevel }
        return frame
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var frame = super.frameOfCell(atColumn: column, row: row)
        // Headers start 4 px left of the rows' chevrons (11 pt for disclosure room + 5 pt left, kept
        // inside the cell's bounds so macOS 12–13's clipsToBounds = true doesn't clip the first letter).
        let shift = isHeader(row) ? min(16, max(0, frame.origin.x)) : level(forRow: row) > 0 ? indentationPerLevel : 0
        frame.origin.x -= shift
        frame.size.width += shift
        // A header spans to the row's right edge (where Hide sits), as a group row did.
        if isHeader(row) { frame.size.width = rect(ofRow: row).maxX - frame.minX }
        return frame
    }
}

/// A section header as MailMate draws it (measured at 1x): 12 pt semibold grey title, and "Hide" (or
/// "Show" once hidden) at the right while the pointer is over the header.
final class SidebarHeaderCell: NSTableCellView {
    /// Shows as about (200, 200, 200) on the dark sidebar, as MailMate's headers do side by side with
    /// these (explicit sRGB greys draw about 15 lighter on this display).
    static let color = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 185 / 255, green: 185 / 255, blue: 185 / 255, alpha: 1) : .secondaryLabelColor
    }
    static let font = NSFont.systemFont(ofSize: 12, weight: .semibold)
    /// The first header (measured at 1x): 15 px from the toolbar to its capitals, 28 px from them to the
    /// middle of the first row. Later ones: 18.5 px from the middle of the row above, 26.5 px below.
    static let firstRowHeight: CGFloat = 32
    static let rowHeight: CGFloat = 22

    private let toggle = NSButton(title: "Hide", target: nil, action: nil)
    /// Not the cell's `textField`: AppKit restyles that one in a group row (smaller, fainter).
    private let label = NSTextField(labelWithString: "")
    var title: String {
        get { label.stringValue }
        set { label.stringValue = newValue }
    }
    var onToggle: () -> Void = {}
    private var titleOffset: NSLayoutConstraint!
    var isFirst = true {
        didSet { titleOffset.constant = isFirst ? 4 : 2 }
    }
    var isHidingSection = false {
        didSet { updateToggle() }
    }
    private var hovering = false {
        didSet { toggle.isHidden = !hovering }
    }

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        let field = label
        titleOffset = field.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 4)
        field.font = Self.font
        field.textColor = Self.color
        toggle.isBordered = false
        toggle.target = self
        toggle.action = #selector(toggleClicked(_:))
        toggle.isHidden = true
        for v in [field, toggle] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            // Leading edge is shifted in `SidebarOutlineView.frameOfCell` so it isn't clipped on macOS 12–13.
            field.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleOffset,
            toggle.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),  // 3 px inside the badges' right edge
            toggle.centerYAnchor.constraint(equalTo: field.centerYAnchor),
        ])
        updateToggle()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func updateToggle() {
        toggle.attributedTitle = NSAttributedString(
            string: isHidingSection ? "Show" : "Hide", attributes: [.font: Self.font, .foregroundColor: Self.color])
    }

    @objc private func toggleClicked(_ sender: Any?) { onToggle() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func prepareForReuse() {
        super.prepareForReuse()
        hovering = false
    }
}

/// A label drawn as it is, not blended with a vibrant (frosted) background behind it.
final class SolidLabel: NSTextField {
    override var allowsVibrancy: Bool { false }
}

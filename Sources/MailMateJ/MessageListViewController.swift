import AppKit
import MailStore

/// A virtualized message list. It holds only the ordered IDs; rows are fetched in blocks
/// around what is visible and kept in a small cache, so memory stays flat for any list size.
@MainActor
final class MessageListViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    enum Column: String {
        case unread, flag, attachment, from, to, subject, date, source

        var title: String {
            switch self {
            case .unread, .flag, .attachment: ""
            case .from: "From"
            case .to: "To"
            case .subject: "Subject"
            case .date: "Date Received"
            case .source: "Source Mailbox"
            }
        }

        /// The header menu's name for it, as MailMate's.
        var menuTitle: String {
            switch self {
            case .unread: "Read"
            case .flag: "Flag"
            case .attachment: "Attachments"
            default: title
            }
        }

        var sortKey: MessageSort.Key? {
            switch self {
            case .from: .from
            case .to: .to
            case .subject: .subject
            case .date: .receivedAt
            case .unread: .unread
            case .flag: .flagged
            default: nil
            }
        }
    }

    var onSelectionChange: ((Int64?) -> Void)?
    var onSortChange: ((MessageSort) -> Void)?
    /// "Show in Finder" chosen from a row's context menu.
    var onShowInFinder: ((Int64) -> Void)?
    /// A message double-clicked.
    var onOpen: ((Int64) -> Void)?
    /// A message's flag cell clicked: the message and whether to flag it (it wasn't) or not.
    var onToggleFlag: ((Int64, Bool) -> Void)?

    /// The list's sort, remembered across launches (per list, keyed by its autosave name).
    private(set) var sort: MessageSort

    private let store: MailStore
    private let columns: [Column]
    private let autosaveName: String
    private let widths: [Column: CGFloat]
    /// Dates as "47 hours ago", "11 days ago" (MailMate's Correspondence pane) instead of day and time.
    private let relativeDates: Bool
    nonisolated(unsafe) private var relativeTimer: Timer?
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    private(set) var ids: [Int64] = []
    private var cache: [Int64: MessageRow] = [:]
    private var suppressSelection = false
    private(set) var tableView: NSTableView = MessageTableView()

    /// Thread layout of the rows, when the list shows threads (see `MailStore.threadedMessages`).
    var threadRows: [Int64: MailStore.ThreadedRow] = [:]
    var showsThreads = false {
        didSet { if showsThreads != oldValue { updateThreadHeader() } }
    }
    /// Threads whose replies show; the others are collapsed (threads start collapsed, as in MailMate).
    var expandedThreads: Set<String> = []
    /// Messages inside open threads whose replies show (branches start folded, as threads do).
    var openedMessages: Set<Int64> = []
    /// Fold or open a row's replies (its chevron, or ← and → on it): the whole thread on its first row.
    var onToggleThread: ((MailStore.ThreadedRow, Bool) -> Void)?

    /// Whether a row's replies are hidden: a thread's first row by the thread, any other by its own.
    func isFolded(_ row: MailStore.ThreadedRow) -> Bool {
        row.depth == 0 ? !expandedThreads.contains(row.thread) : !openedMessages.contains(row.id)
    }

    private static let blockSize = 150
    private static let cacheLimit = 3000

    init(
        store: MailStore, columns: [Column], autosaveName: String, widths: [Column: CGFloat] = [:],
        defaultSort: MessageSort = .newestFirst, relativeDates: Bool = false
    ) {
        self.store = store
        self.columns = columns
        threadColumn = columns.contains(.from) ? .from : .subject
        self.autosaveName = autosaveName
        self.widths = widths
        self.relativeDates = relativeDates
        sort = Self.savedSort(autosaveName) ?? defaultSort
        super.init(nibName: nil, bundle: nil)
        observers.append(NotificationCenter.default.addObserver(forName: MailboxColors.didChange, object: nil, queue: .main) { [weak self] note in
            let listAffected = (note.userInfo?[MailboxColors.listAffectedKey] as? Bool) ?? true
            MainActor.assumeIsolated {  // Rows take their mailboxes' new colors (skip when only a non-list color/symbol changed).
                guard let self, self.isViewLoaded, listAffected else { return }
                self.colorGeneration += 1
                self.rowColors.removeAll()
                self.colorRequested.removeAll()
                self.tableView.reloadData()
            }
        })
    }

    deinit {
        relativeTimer?.invalidate()
        observers.forEach(NotificationCenter.default.removeObserver)
        NotificationCenter.default.removeObserver(self)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func loadView() {
        // "Today" and "Yesterday" move on at midnight, even in a list left open for days.
        NotificationCenter.default.addObserver(
            self, selector: #selector(dayChanged), name: .NSCalendarDayChanged, object: nil)
        if relativeDates {
            // "3 minutes ago" moves on by the minute; only the visible dates are redrawn.
            relativeTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshVisibleDates() }
            }
        }
        let table = tableView
        (table as? MessageTableView)?.onArrow = { [weak self] expand in self?.arrowKey(expand: expand) ?? false }
        (table as? MessageTableView)?.onFlagClick = { [weak self] index in
            guard let self, let row = row(at: index) else { return }
            onToggleFlag?(row.id, !row.isFlagged)
        }
        (table as? MessageTableView)?.onChevronClick = { [weak self] index, point in
            self?.chevronClicked(row: index, at: point) ?? false
        }
        // The rows draw their cells where the columns are (see `MessageRowView`).
        for name in [NSTableView.columnDidResizeNotification, NSTableView.columnDidMoveNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(columnsChanged(_:)), name: name, object: table)
        }
        table.target = self
        table.doubleAction = #selector(rowDoubleClicked(_:))
        table.style = .fullWidth
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.rowHeight = 17  // MailMate density: 13 pt text in 17 pt rows.
        table.intercellSpacing = NSSize(width: 6, height: 0)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.gridStyleMask = []

        // A column added since the layout was saved starts hidden (before the table sizes its columns).
        let saved = Self.savedColumnIDs(autosaveName)
        for column in columns {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(column.rawValue))
            c.title = column.title
            c.isHidden = saved?.contains(column.rawValue) == false
            switch column {
            case .unread, .flag, .attachment:
                c.width = 16
                c.minWidth = 16
                c.maxWidth = 16
                c.resizingMask = []
                let symbol = column == .flag ? "flag.fill" : column == .attachment ? "paperclip" : "circle.fill"
                // As title text, not the cell's image, which the header draws at reduced opacity.
                // Paperclip in Medium: Regular's thin diagonals blur to grey at 1x (MailMate's are crisp).
                if let image = Self.headerSymbol(
                    symbol, pointSize: column == .unread ? 9 : 11, weight: column == .attachment ? .medium : .regular)
                {
                    let attachment = NSTextAttachment()
                    attachment.image = image
                    // Placed against the title text as MailMate places them (measured at 1x).
                    attachment.bounds = NSRect(
                        x: 0, y: column == .unread ? 0 : column == .flag ? -1 : -2,
                        width: image.size.width, height: image.size.height)
                    let title = NSMutableAttributedString(attachment: attachment)
                    let style = NSMutableParagraphStyle()
                    style.alignment = .center
                    title.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: title.length))
                    let cell = IconHeaderCell()
                    cell.attributedStringValue = title
                    c.headerCell = cell
                }
            case .from, .to:
                c.width = 220
                c.minWidth = 80
                c.resizingMask = [.userResizingMask, .autoresizingMask]
            case .subject:
                c.width = 460
                c.minWidth = 120
                c.resizingMask = [.userResizingMask, .autoresizingMask]
            case .date:
                c.width = 140
                c.minWidth = 90
                c.resizingMask = .userResizingMask
            case .source:
                c.width = 170
                c.minWidth = 80
                c.resizingMask = [.userResizingMask, .autoresizingMask]
            }
            if let width = widths[column] { c.width = width }
            if let key = column.sortKey {
                c.sortDescriptorPrototype = NSSortDescriptor(key: key.rawValue, ascending: !key.startsDescending)
            }
            table.addTableColumn(c)
        }
        table.autosaveName = autosaveName
        table.autosaveTableColumns = true
        // The saved layout puts a column it doesn't know last; it goes after the one it follows here.
        for (index, column) in columns.enumerated() where index > 0 && saved?.contains(column.rawValue) == false {
            let after = table.column(withIdentifier: NSUserInterfaceItemIdentifier(columns[index - 1].rawValue))
            let at = table.column(withIdentifier: NSUserInterfaceItemIdentifier(column.rawValue))
            if after >= 0, at >= 0, at != after + 1 { table.moveColumn(at, toColumn: at > after ? after + 1 : after) }
        }
        table.sortDescriptors = [NSSortDescriptor(key: sort.key.rawValue, ascending: sort.ascending)]
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        headerMenu.delegate = self
        refreshVisibleColumns()
        applyColumns()
        table.dataSource = self
        table.delegate = self

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(clipMoved(_:)), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        let container = NSView()
        for v in [resultBar, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(v)
        }
        resultBar.isHidden = true
        // The window's content runs under the toolbar: the bar sits below it, and the list keeps running
        // under the toolbar while there's no bar (the scroll view insets itself).
        listUnderToolbar = scroll.topAnchor.constraint(equalTo: container.topAnchor)
        listUnderBar = scroll.topAnchor.constraint(equalTo: resultBar.bottomAnchor)
        NSLayoutConstraint.activate([
            resultBar.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor),
            resultBar.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            resultBar.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            listUnderToolbar,
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view = container
    }

    // MARK: Result bar

    private let resultBar = ResultBar()
    private var listUnderToolbar: NSLayoutConstraint!
    private var listUnderBar: NSLayoutConstraint!

    #if DEBUG
        var debugResultBar: String {
            resultBar.isHidden ? "no bar" : "bar \"\(resultBar.debugTitle)\" \(resultBar.debugButtons.joined(separator: " "))"
        }
        func debugClickResultBar(_ title: String) { resultBar.debugClick(title) }
    #endif

    /// MailMate's bar over a search result's list ("Same thread"), with Cancel; nil hides it.
    func showResultBar(_ title: String?, symbol: String = "", onCancel: @escaping () -> Void = {}) {
        showResultBar(title, symbol: symbol, buttons: [("Cancel", onCancel)])
    }

    /// The bar with its buttons (Cancel last) and a custom search's conditions below its title.
    func showResultBar(_ title: String?, symbol: String, buttons: [ResultBar.Button], editor: NSView? = nil) {
        resultBar.show(title: title ?? "", symbol: symbol, buttons: title == nil ? [] : buttons, editor: title == nil ? nil : editor)
        resultBar.isHidden = title == nil
        listUnderToolbar.isActive = title == nil
        listUnderBar.isActive = title != nil
    }

    /// The custom search's conditions changed height.
    func resultBarResized() { resultBar.editorResized() }

    // MARK: Data

    /// Bumped whenever the list's rows or selection change (for O(1) validation caches).
    private(set) var selectionVersion = 0

    var hasSelection: Bool { !tableView.selectedRowIndexes.isEmpty }
    var selectionCount: Int { tableView.selectedRowIndexes.count }

    var selectedIDs: [Int64] {
        tableView.selectedRowIndexes.compactMap { $0 < ids.count ? ids[$0] : nil }
    }

    var selectedID: Int64? {
        guard tableView.selectedRowIndexes.count == 1, let row = tableView.selectedRowIndexes.first, row < ids.count else { return nil }
        return ids[row]
    }

    /// How many messages the selection stands for, as MailMate counts them: a folded row its replies too.
    var selectedMessageCount: Int {
        selectedIDs.reduce(0) { count, id in
            guard let thread = threadRows[id], thread.hasReplies, isFolded(thread) else { return count + 1 }
            return count + 1 + thread.replyCount
        }
    }

    /// Where the list is scrolled, as "message X's top edge is `offset` points below the top of the view",
    /// so it survives rows being inserted or removed above it.
    struct ScrollAnchor {
        let id: Int64
        let offset: CGFloat
    }

    enum Scroll {
        /// Keep the same messages in view (used when data changes underneath the user).
        case keepPosition
        /// Return to a saved position; falls back to centering the selection.
        case restore(ScrollAnchor?)
        /// Bring the first selected message fully into view: centered if it was off-screen, scrolled just
        /// enough if it was cut off at an edge.
        case toSelection
        /// Bring a specific message into view.
        case toMessage(Int64?)
    }

    /// Whether the list keeps the end new mail arrives at (the top, or the bottom when oldest first) in
    /// view: until the user scrolls that end out of view, and again once they scroll back to it. The
    /// list's own scrolling (a reload, a position restored) leaves it as it is.
    var followsNewest = true
    /// Above 0 while the list scrolls itself, not the user.
    private var scrollingItself = 0
    private var lastClipOrigin: NSPoint?

    /// Whether the end new mail arrives at is in view (with no rows, it is).
    var showsNewestEnd: Bool { ids.isEmpty || isRowFullyVisible(sort.ascending ? ids.count - 1 : 0) }

    /// How a reload that brought new mail scrolls: to the end it arrives at while following it (sorted by
    /// date), otherwise keeping the user's position.
    func followingScroll(to newIDs: [Int64]) -> Scroll {
        guard sort.key == .receivedAt, followsNewest else { return .keepPosition }
        return .toMessage(sort.ascending ? newIDs.last : newIDs.first)
    }

    /// The user scrolled (the wheel, the scroller, keys, the selection moving off screen): following new
    /// mail stops if the end it arrives at went out of view, and starts again once it's back.
    @objc private func clipMoved(_ notification: Notification) {
        guard let clip = tableView.enclosingScrollView?.contentView else { return }
        // A resize alone moves no rows (with the newest at the bottom, it may leave view unscrolled).
        defer { lastClipOrigin = clip.bounds.origin }
        guard scrollingItself == 0, clip.bounds.origin != lastClipOrigin, view.window?.isVisible == true else { return }
        let follows = showsNewestEnd
        #if DEBUG
            if follows != followsNewest, ProcessInfo.processInfo.environment["MMJ_DEBUG_FOLLOW"] != nil {
                NSLog("MMJ follow: user scrolled to y \(clip.bounds.minY), following \(follows)")
            }
        #endif
        followsNewest = follows
    }

    /// Whether the message's row is entirely in view (not cut off or under the column header).
    func isFullyVisible(_ id: Int64?) -> Bool {
        guard let id, let row = ids.firstIndex(of: id) else { return false }
        return isRowFullyVisible(row)
    }

    /// Whether `row` is entirely in view (O(1): avoids scanning `ids` on every scroll frame).
    private func isRowFullyVisible(_ row: Int) -> Bool {
        guard row >= 0, row < ids.count, let span = rowSpan else { return false }
        // Vertically only: rows can be a little wider than the visible area (column widths).
        let rect = tableView.rect(ofRow: row)
        return rect.minY + 1 >= span.top && rect.maxY - 1 <= span.bottom
    }

    /// Where rows can be seen, top to bottom in the table's coordinates: the list runs under the toolbar
    /// and the column header, which the insets cover both of, or the header alone floats over.
    private var rowSpan: (top: CGFloat, bottom: CGFloat)? {
        guard let clip = tableView.enclosingScrollView?.contentView else { return nil }
        let visible = tableView.convert(clip.bounds, from: clip)
        return (visible.minY + max(clip.contentInsets.top, tableView.headerView?.frame.height ?? 0), visible.maxY - clip.contentInsets.bottom)
    }

    /// Scrolls a row fully into view: to the middle when none of it shows, else just enough to show what
    /// was cut off at the top or the bottom.
    private func reveal(_ row: Int) {
        guard let span = rowSpan, let clip = tableView.enclosingScrollView?.contentView else { return }
        let rect = tableView.rect(ofRow: row)
        if rect.maxY <= span.top || rect.minY >= span.bottom { return center(row) }
        if rect.minY < span.top {
            scrollClip(toY: clip.bounds.minY - (span.top - rect.minY))
        } else if rect.maxY > span.bottom {
            scrollClip(toY: clip.bounds.minY + (rect.maxY - span.bottom))
        }
    }

    var scrollAnchor: ScrollAnchor? {
        guard let clip = tableView.enclosingScrollView?.contentView, !ids.isEmpty else { return nil }
        let top = clip.bounds.minY
        let row = tableView.row(at: NSPoint(x: 0, y: max(top, 0)))
        guard row >= 0, row < ids.count else { return nil }
        return ScrollAnchor(id: ids[row], offset: top - tableView.rect(ofRow: row).minY)
    }

    /// Replaces the list without firing `onSelectionChange`. `selecting: nil` keeps the current
    /// selection (where those messages still exist); `[]` clears it.
    /// Shows the replies under `id` opening or closing, with the rows sliding in or out as MailMate
    /// animates its threads. Returns false if the new list differs in any other way (reload instead).
    func animateBranch(of id: Int64, to newIDs: [Int64], selecting: [Int64]) -> Bool {
        guard let row = ids.firstIndex(of: id), newIDs.firstIndex(of: id) == row else { return false }
        let start = row + 1, delta = newIDs.count - ids.count
        let (longer, shorter) = delta >= 0 ? (newIDs, ids) : (ids, newIDs)
        let count = abs(delta)
        guard longer[..<start] == shorter[..<start], longer[(start + count)...] == shorter[start...] else { return false }
        #if DEBUG
            NSLog("MMJ animateBranch: \(delta > 0 ? "insert" : "remove") \(count) row(s) after row \(row)")
        #endif
        scrollingItself += 1
        defer { scrollingItself -= 1 }
        suppressSelection = true
        ids = newIDs
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            if delta > 0 {
                tableView.insertRows(at: IndexSet(start..<(start + count)), withAnimation: .slideDown)
            } else if delta < 0 {
                tableView.removeRows(at: IndexSet(start..<(start + count)), withAnimation: .slideUp)
            }
        }
        // The toggled row's chevron turns.
        redrawRows([row])
        tableView.selectRowIndexes(IndexSet(Self.rows(of: selecting, in: newIDs)), byExtendingSelection: false)
        selectionVersion += 1
        suppressSelection = false
        return true
    }

    func setIDs(_ newIDs: [Int64], selecting: [Int64]? = nil, scroll: Scroll = .keepPosition) {
        let wanted = selecting ?? selectedIDs
        let anchor = scrollAnchor
        scrollingItself += 1
        defer { scrollingItself -= 1 }

        ids = newIDs
        cache.removeAll(keepingCapacity: true)
        colorGeneration += 1
        rowColors.removeAll(keepingCapacity: true)
        colorRequested.removeAll(keepingCapacity: true)
        suppressSelection = true
        tableView.reloadData()
        let indexes = IndexSet(Self.rows(of: wanted, in: newIDs))
        tableView.selectRowIndexes(indexes, byExtendingSelection: false)
        selectionVersion += 1
        suppressSelection = false

        switch scroll {
        case .keepPosition:
            if let anchor { restore(anchor) }
        case .restore(let saved):
            if !(saved.map(restore) ?? false), let row = indexes.first { center(row) }
        case .toSelection:
            if let row = indexes.first { reveal(row) }
        case .toMessage(let id):
            if let id, let row = newIDs.firstIndex(of: id) { tableView.scrollRowToVisible(row) }
        }
    }

    /// Scrolls `edge` into view while the selection, if any, is in view now and stays in view.
    func scrollToEdge(_ edge: Int64?) {
        guard let edge, let row = ids.firstIndex(of: edge), !isFullyVisible(edge) else { return }
        let selected = selectedIDs
        guard selected.allSatisfy(isFullyVisible), let anchor = scrollAnchor else { return }
        scrollingItself += 1
        defer { scrollingItself -= 1 }
        tableView.scrollRowToVisible(row)
        if !selected.allSatisfy(isFullyVisible) { restore(anchor) }
    }

    @discardableResult
    private func restore(_ anchor: ScrollAnchor) -> Bool {
        guard let row = ids.firstIndex(of: anchor.id) else { return false }
        scrollClip(toY: tableView.rect(ofRow: row).minY + anchor.offset)
        return true
    }

    private func center(_ row: Int) {
        guard let clip = tableView.enclosingScrollView?.contentView else { return }
        scrollClip(toY: tableView.rect(ofRow: row).midY - clip.bounds.height / 2)
    }

    private func scrollClip(toY y: CGFloat) {
        guard let scrollView = tableView.enclosingScrollView else { return }
        let clip = scrollView.contentView
        let target = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: y), size: clip.bounds.size))
        clip.scroll(to: target.origin)
        scrollView.reflectScrolledClipView(clip)
    }

    /// The rows of these messages in `ids`: looked up one by one for a few, through a dictionary for
    /// many (restoring a Select All of tens of thousands compared every pair).
    static func rows(of wanted: [Int64], in ids: [Int64]) -> [Int] {
        guard wanted.count > 8 else { return wanted.compactMap { ids.firstIndex(of: $0) } }
        let index = Dictionary(ids.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return wanted.compactMap { index[$0] }
    }

    /// Shows a message as read or unread right away, before the store's change reaches the list.
    func showSeen(_ seen: Bool, id: Int64) { showSeen(seen, ids: [id]) }

    /// Shows messages as read or unread right away (the rows loaded; the others load so from the store).
    func showSeen(_ seen: Bool, ids changing: [Int64]) {
        update(changing) { row in
            guard row.isSeen != seen else { return false }
            row.isSeen = seen
            return true
        }
    }

    /// Shows messages as flagged or not at once, before the store's change comes back.
    func showFlagged(_ flagged: Bool, ids changing: [Int64]) {
        update(changing) { row in
            guard row.isFlagged != flagged else { return false }
            row.isFlagged = flagged
            return true
        }
    }

    /// Changes the loaded rows of these messages and redraws them, in one go.
    private func update(_ changing: [Int64], _ change: (inout MessageRow) -> Bool) {
        var changed: [Int64] = []
        for id in changing {
            guard var row = cache[id], change(&row) else { continue }
            cache[id] = row
            changed.append(id)
        }
        guard !changed.isEmpty else { return }
        redrawRows(IndexSet(Self.rows(of: changed, in: ids)))
    }

    private func row(at index: Int) -> MessageRow? {
        guard index < ids.count else { return nil }
        if let row = cache[ids[index]] { return row }
        if cache.count > Self.cacheLimit {
            let keepLow = max(0, index - Self.cacheLimit / 4)
            let keepHigh = min(ids.count, index + Self.cacheLimit / 4)
            let keep = Set(ids[keepLow..<keepHigh])
            cache = cache.filter { keep.contains($0.key) }
            rowColors = rowColors.filter { keep.contains($0.key) }
            colorRequested = colorRequested.filter { keep.contains($0) }
        }
        let lower = max(0, index - Self.blockSize / 3)
        let upper = min(ids.count, lower + Self.blockSize)
        let block = Array(ids[lower..<upper])
        for row in (try? store.rows(ids: block)) ?? [] {
            cache[row.id] = row
        }
        let queries = MailboxColors.listColorQueries(viewing: colorKey)
        if !queries.isEmpty {
            let unrequested = block.filter { colorRequested.insert($0).inserted }
            if !unrequested.isEmpty {
                let gen = colorGeneration
                let store = self.store
                Task { [weak self] in
                    let resolved = await Task.detached(priority: .userInitiated) {
                        MailboxColors.resolveListColors(for: unrequested, store: store, queries: queries)
                    }.value
                    guard let self, self.colorGeneration == gen, !resolved.isEmpty else { return }
                    self.rowColors.merge(resolved) { _, new in new }
                    let changedRows = IndexSet(Self.rows(of: Array(resolved.keys), in: self.ids))
                    if !changedRows.isEmpty { self.redrawRows(changedRows) }
                }
            }
        }
        return cache[ids[index]]
    }

    /// Text colors of rows in mailboxes that use their color in the message list (fetched asynchronously).
    private var rowColors: [Int64: NSColor] = [:]
    private var colorRequested: Set<Int64> = []
    private var colorGeneration = 0
    /// The sidebar mailbox this list shows, whose colored submailboxes color its rows (nil: none).
    var colorKey: String?

    // MARK: Columns

    /// The mailbox whose columns the list shows (see `ListColumns`), and whether it holds sent mail,
    /// which shows To in place of From. Nil: the list keeps its columns (Correspondence).
    var columnsMailbox: (key: String, sent: Bool)? {
        didSet { applyColumns() }
    }

    private let headerMenu = NSMenu()
    private let columnLayout = MessageRowColumnLayout()
    private var visibleColumns: [Column] = []

    /// From, To or Subject: the one that holds the threads, as MailMate's outline column.
    private static let textColumns: [Column] = [.from, .to, .subject]

    private func refreshVisibleColumns() {
        visibleColumns = columns.filter { isShown($0) }
    }

    private func applyColumns() {
        guard isViewLoaded, let columnsMailbox else { return }
        tableView.headerView?.menu = headerMenu
        var shown = ListColumns.columns(for: columnsMailbox.key, sent: columnsMailbox.sent)
        if shown.isDisjoint(with: Self.textColumns) { shown.insert(.subject) }
        let before = tableView.tableColumns.filter { !$0.isHidden }
        let total = before.reduce(0) { $0 + $1.width + tableView.intercellSpacing.width }
        let style = tableView.columnAutoresizingStyle
        tableView.columnAutoresizingStyle = .noColumnAutoresizing  // widths are set here, not spread by the table
        for c in tableView.tableColumns {
            guard let column = Column(rawValue: c.identifier.rawValue) else { continue }
            c.isHidden = !shown.contains(column)
        }
        let after = tableView.tableColumns.filter { !$0.isHidden }
        if before != after { layOut(leaving: before, for: after, total: total) }
        tableView.columnAutoresizingStyle = style
        refreshVisibleColumns()
        let threads = Self.textColumns.first { shown.contains($0) && columns.contains($0) } ?? .subject
        if threads != threadColumn {
            threadColumn = threads
            updateThreadHeader()
            columnLayout.invalidate()
            tableView.reloadData()
        } else if before != after {
            columnLayout.invalidate()
            tableView.enumerateAvailableRowViews { view, index in
                guard let rowView = view as? MessageRowView, index < self.ids.count else { return }
                rowView.content = self.content(at: index)
                rowView.redraw()
            }
        }
    }

    private var widthsKey: String { "\(autosaveName).Widths" }

    /// Each set of columns keeps its widths (Inbox's with From, Sent's with To), fitted to the list's
    /// width, which the text columns share as they do when it's resized. A set shown for the first time
    /// starts from the widths the columns last had.
    private func layOut(leaving before: [NSTableColumn], for after: [NSTableColumn], total: CGFloat) {
        func id(_ set: [NSTableColumn]) -> String { set.map(\.identifier.rawValue).sorted().joined(separator: ",") }
        var stored = UserDefaults.standard.dictionary(forKey: widthsKey) as? [String: [String: Double]] ?? [:]
        stored[id(before)] = Dictionary(uniqueKeysWithValues: before.map { ($0.identifier.rawValue, Double($0.width)) })
        UserDefaults.standard.set(stored, forKey: widthsKey)
        if let widths = stored[id(after)] {
            for c in after { if let width = widths[c.identifier.rawValue] { c.width = width } }
        }
        let flexible = after.filter { $0.resizingMask.contains(.autoresizingMask) }
        let room = total - after.reduce(0) { $0 + tableView.intercellSpacing.width + (flexible.contains($1) ? 0 : $1.width) }
        let current = flexible.reduce(0) { $0 + $1.width }
        guard current > 0, room > 0, abs(room - current) >= 0.5 else { return }
        var left = room
        for c in flexible.dropLast() {
            c.width = max(c.minWidth, (c.width * room / current).rounded())
            left -= c.width
        }
        flexible.last.map { $0.width = max($0.minWidth, left) }
    }

    private func isShown(_ column: Column) -> Bool {
        tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(column.rawValue))?.isHidden == false
    }

    /// MailMate's column menu: every column by name, checked when shown, then the defaults. The last of
    /// From, To and Subject stays, holding the threads.
    private func fillHeaderMenu(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let columnsMailbox else { return }
        let lastText = Self.textColumns.filter(isShown).count == 1
        for column in columns.sorted(by: { $0.menuTitle < $1.menuTitle }) {
            let item = menu.addItem(withTitle: column.menuTitle, action: #selector(toggleColumn(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = column.rawValue
            item.state = isShown(column) ? .on : .off
            item.isEnabled = !(lastText && isShown(column) && Self.textColumns.contains(column))
        }
        menu.addItem(.separator())
        let customized = ListColumns.isCustomized(columnsMailbox.key)
        for (title, action) in [
            ("Use as Default Columns", #selector(useAsDefaultColumns(_:))),
            ("Revert to Default Columns", #selector(revertToDefaultColumns(_:))),
        ] {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = customized
        }
    }

    @objc private func toggleColumn(_ sender: NSMenuItem) {
        guard let columnsMailbox, let column = (sender.representedObject as? String).flatMap(Column.init) else { return }
        var shown = Set(columns.filter(isShown))
        if shown.contains(column) { shown.remove(column) } else { shown.insert(column) }
        ListColumns.set(shown, for: columnsMailbox.key, sent: columnsMailbox.sent)
        applyColumns()
    }

    @objc private func useAsDefaultColumns(_ sender: Any?) {
        guard let columnsMailbox else { return }
        ListColumns.useAsDefault(columnsMailbox.key, sent: columnsMailbox.sent)
        applyColumns()
    }

    @objc private func revertToDefaultColumns(_ sender: Any?) {
        guard let columnsMailbox else { return }
        ListColumns.revert(columnsMailbox.key)
        applyColumns()
    }

    #if DEBUG
        /// The header menu as a right-click builds it, running the item titled `run` first, if any.
        func debugHeaderMenu(run: String?) -> [String] {
            let menu = NSMenu()
            fillHeaderMenu(menu)
            if let item = menu.items.first(where: { $0.title == run }), let action = item.action, item.isEnabled {
                NSApp.sendAction(action, to: item.target, from: item)
                fillHeaderMenu(menu)
            }
            return menu.items.map { item in
                item.isSeparatorItem ? "—" : (item.state == .on ? "✓ " : "") + item.title + (item.isEnabled ? "" : " (off)")
            }
        }

        /// The shown columns, left to right, the one holding threads marked.
        var debugColumns: String {
            tableView.tableColumns.filter { !$0.isHidden }.map { c in
                c.identifier.rawValue + (c.identifier.rawValue == threadColumn.rawValue ? "*" : "") + " \(Int(c.width))"
            }.joined(separator: " ")
        }
    #endif

    // MARK: NSTableViewDataSource / Delegate

    #if DEBUG
        /// Read rows with unread replies (at any depth), with their depth and text weight.
        func debugUnreadThreads() -> [String] {
            ids.indices.compactMap { index in
                guard let row = row(at: index), row.isSeen, let thread = threadRows[row.id], thread.hasReplies, thread.anyUnread
                else { return nil }
                let weight = NSFontManager.shared.weight(of: content(at: index).font)
                return "\(row.id) depth=\(thread.depth) open=\(!isFolded(thread)) dot=\(showsUnread(row)) weight=\(weight)"
            }
        }
    #endif

    func numberOfRows(in tableView: NSTableView) -> Int { ids.count }

    /// Unread dot and bold text, as MailMate shows them: a folded row (a closed thread, or a message
    /// inside one whose replies are hidden) is unread if a message it stands for is; any other row goes
    /// by its own message (which `showSeen` changes at once).
    private func showsUnread(_ row: MessageRow) -> Bool {
        if !row.isSeen { return true }
        guard let thread = threadRows[row.id] else { return false }
        return hidesUnread(thread)
    }

    /// A folded row with an unread reply under it (the replies hidden).
    func hidesUnread(_ row: MailStore.ThreadedRow) -> Bool {
        row.hasReplies && row.anyUnread && isFolded(row)
    }

    /// A folded row with a flagged reply under it (the replies hidden).
    private func showsFlaggedReply(_ row: MessageRow) -> Bool {
        guard let thread = threadRows[row.id], thread.flaggedReply else { return false }
        return isFolded(thread)
    }

    /// A closed thread shows when its newest message arrived, where the thread sorts by date; any other
    /// row its own date.
    private func shownDate(_ row: MessageRow) -> Date {
        guard let thread = threadRows[row.id], thread.size > 1, !expandedThreads.contains(thread.thread) else {
            return row.receivedAt
        }
        return Date(timeIntervalSince1970: thread.newestAt)
    }

    /// No cell views: each row draws its cells (see `MessageRowView`).
    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? { nil }

    private static let rowViewID = NSUserInterfaceItemIdentifier("message")

    func tableView(_ tableView: NSTableView, rowViewForRow index: Int) -> NSTableRowView? {
        let view = tableView.makeView(withIdentifier: Self.rowViewID, owner: nil) as? MessageRowView
            ?? MessageRowView(identifier: Self.rowViewID)
        view.table = tableView
        view.columnLayout = columnLayout
        view.content = content(at: index)
        return view
    }

    /// What a row shows, column by column: the text in bold while unread, in its mailbox's color.
    private func content(at index: Int) -> MessageRowView.Content {
        guard let row = row(at: index) else { return MessageRowView.Content() }
        let unread = showsUnread(row)
        let active = visibleColumns.isEmpty ? columns : visibleColumns
        var cells: [String: MessageRowView.Cell] = Dictionary(minimumCapacity: active.count)
        for column in active { cells[column.rawValue] = cell(column, row, unread: unread) }
        return MessageRowView.Content(cells: cells, font: Self.font(bold: unread), color: rowColors[row.id])
    }

    private func cell(_ column: Column, _ row: MessageRow, unread: Bool) -> MessageRowView.Cell {
        switch column {
        case .unread:
            // Read and replied shows the arrow.
            if unread { return .icon(Self.unreadDot, tint: .controlAccentColor) }
            return .icon(row.isAnswered ? Self.repliedArrow : nil, tint: .labelColor)
        case .flag:
            // Red on a selected row too, as MailMate's (see `rowFlag`).
            if row.isFlagged { return .icon(Self.rowFlag, tint: .systemRed) }
            // A folded thread with a flagged reply: MailMate's hollow flag, in the text's color.
            return .icon(showsFlaggedReply(row) ? Self.replyFlag : nil, tint: .labelColor)
        case .attachment:
            return .icon(row.hasAttachment ? Self.rowPaperclip : nil, tint: .labelColor)
        case threadColumn where showsThreads:
            let text = switch column {
            case .from: row.fromDisplay
            case .to: row.toDisplay
            default: row.subject.isEmpty ? "(no subject)" : row.subject
            }
            let thread = threadRows[row.id]
            var chevron: NSImage?
            if let thread, thread.hasReplies { chevron = isFolded(thread) ? Self.chevronRight : Self.chevronDown }
            return .thread(text, depth: thread?.depth ?? 0, chevron: chevron)
        case .date:
            let date = shownDate(row)
            if relativeDates { return .text(Formatters.relative(date)) }
            return .date(day: Formatters.listDay(date), time: Formatters.listTime(date))
        case .source:
            return .text("\(row.mailboxName) – \(row.accountName)")
        case .subject:
            return .text(row.subject.isEmpty ? "(no subject)" : row.subject)
        case .to:
            return .text(row.toDisplay)
        case .from:
            return .text(row.fromDisplay)
        }
    }

    /// Draws these rows again from their messages; rows not on screen are drawn when they come into view.
    private func redrawRows(_ indexes: IndexSet) {
        for index in indexes where index < ids.count {
            (tableView.rowView(atRow: index, makeIfNecessary: false) as? MessageRowView)?.content = content(at: index)
        }
    }

    /// The columns moved, changed width, or came or went: the rows draw their cells in their new places.
    @objc private func columnsChanged(_ notification: Notification?) {
        columnLayout.invalidate()
        tableView.enumerateAvailableRowViews { view, _ in (view as? MessageRowView)?.redraw() }
    }

    /// A click on a thread's chevron opens or folds it, and leaves the selection as it is (as the
    /// chevron's button did). Whether the click was on one.
    private func chevronClicked(row index: Int, at point: NSPoint) -> Bool {
        guard showsThreads, index < ids.count, let thread = threadRows[ids[index]], thread.hasReplies,
            let column = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == threadColumn.rawValue && !$0.isHidden })
        else { return false }
        let chevron = MessageRowDrawing.chevronFrame(in: tableView.frameOfCell(atColumn: column, row: index), depth: thread.depth)
        guard chevron.contains(point) else { return false }
        onToggleThread?(thread, !isFolded(thread))
        return true
    }

    private func refreshVisibleDates() {
        let rows = tableView.rows(in: tableView.visibleRect)
        guard rows.length > 0 else { return }
        redrawRows(IndexSet(integersIn: rows.location..<NSMaxRange(rows)))
    }

    /// Foundation posts NSCalendarDayChanged on a background queue, so this must be nonisolated:
    /// a main-actor @objc method traps on Swift 6's executor check before its body runs.
    @objc nonisolated private func dayChanged() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.redrawDates() }
        }
    }

    private func redrawDates() {
        var shown = IndexSet()
        tableView.enumerateAvailableRowViews { _, index in shown.insert(index) }
        redrawRows(shown)
    }

    /// A click changes the selection on mouse-down but reports it only on mouse-up; reporting it while
    /// it's changing shows (and marks read) the message at once, as the arrow keys do.
    private var reportedWhileChanging: [Int64]?

    func tableViewSelectionIsChanging(_ notification: Notification) {
        // Only for the mouse: for the arrow keys this comes before the selection moves.
        guard !suppressSelection, [.leftMouseDown, .leftMouseDragged].contains(NSApp.currentEvent?.type) else { return }
        selectionVersion += 1
        let selection = selectedIDs
        guard selection != reportedWhileChanging else { return }
        reportedWhileChanging = selection
        onSelectionChange?(selectedID)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        selectionVersion += 1
        guard !suppressSelection else { return }
        defer { reportedWhileChanging = nil }
        if reportedWhileChanging == selectedIDs { return }  // Already reported on mouse-down.
        onSelectionChange?(selectedID)
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let first = tableView.sortDescriptors.first, let key = first.key.flatMap(MessageSort.Key.init) else { return }
        sort = MessageSort(key: key, ascending: first.ascending)
        UserDefaults.standard.set(["key": key.rawValue, "ascending": first.ascending], forKey: Self.sortDefaultsKey(autosaveName))
        onSortChange?(sort)
    }

    private static func sortDefaultsKey(_ name: String) -> String { "\(name).Sort" }

    /// The columns of the layout the table saved under this name (AppKit's own record), if any.
    private static func savedColumnIDs(_ name: String) -> Set<String>? {
        guard let data = UserDefaults.standard.data(forKey: "NSTableView Columns v3 \(name)"),
            let archive = try? NSKeyedUnarchiver(forReadingFrom: data),
            let saved = archive.decodeObject(
                of: [NSArray.self, NSDictionary.self, NSString.self, NSNumber.self], forKey: "Array") as? [[String: Any]]
        else { return nil }
        return Set(saved.compactMap { $0["Identifier"] as? String })
    }

    private static func savedSort(_ name: String) -> MessageSort? {
        guard let saved = UserDefaults.standard.dictionary(forKey: sortDefaultsKey(name)),
            let key = (saved["key"] as? String).flatMap(MessageSort.Key.init),
            let ascending = saved["ascending"] as? Bool
        else { return nil }
        return MessageSort(key: key, ascending: ascending)
    }

    // MARK: Context menu

    /// Adds the window's message actions for these messages to the context menu.
    var addContextItems: ((NSMenu, [Int64]) -> Void)?

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === headerMenu { return fillHeaderMenu(menu) }
        fillContextMenu(menu, row: tableView.clickedRow)
    }

    private func fillContextMenu(_ menu: NSMenu, row: Int) {
        menu.removeAllItems()
        guard row >= 0, row < ids.count else { return }
        // As in MailMate (and macOS lists): inside the selection the menu acts on the selection; outside
        // it, on the clicked message alone, which isn't selected (so it isn't opened, nor marked read).
        let targets = tableView.selectedRowIndexes.contains(row) ? selectedIDs : [ids[row]]
        addContextItems?(menu, targets)
        if menu.numberOfItems > 0 { menu.addItem(.separator()) }
        let item = menu.addItem(withTitle: "Show in Finder", action: #selector(showInFinderClicked(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = ids[row]
    }

    #if DEBUG
        /// A thread row's cell `depth` levels down in a column `width` wide, its chevron showing, drawn in
        /// a strip 120 pt wider (to show anything spilling past the column) to `path`; its parts' frames logged.
        func debugRenderThreadCell(depth: Int, width: CGFloat, to path: String) {
            let strip = DebugDrawingView(frame: NSRect(x: 0, y: 0, width: width + 120, height: 17))
            strip.appearance = tableView.effectiveAppearance
            let cell = NSRect(x: 0, y: 0, width: width, height: 17)
            let style = MessageRowDrawing.Style(font: Self.font(bold: false), color: .labelColor, emphasized: false)
            strip.drawing = { view in
                MessageRowDrawing.draw(
                    .thread("RE: Thank you for applying via LinkedIn", depth: depth, chevron: Self.chevronDown), in: cell, style: style,
                    view: view)
            }
            guard let rep = strip.bitmapImageRepForCachingDisplay(in: strip.bounds) else { return }
            strip.cacheDisplay(in: strip.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            let indent = CGFloat(MessageRowDrawing.threadLevels(depth: depth, width: width)) * 8
            NSLog("MMJ thread cell depth \(depth) width \(width): text from \(13 + indent) (\(width - 13 - indent) wide), chevron \(NSStringFromRect(MessageRowDrawing.chevronFrame(in: cell, depth: depth)))")
        }

        /// Opens the first folded row with replies at `depth` (a thread's first row at 0); whether there was one.
        func debugOpenThread(depth: Int) -> Bool {
            guard let index = ids.indices.first(where: { index in
                threadRows[ids[index]].map { $0.depth == depth && $0.hasReplies && isFolded($0) } ?? false
            }), let thread = threadRows[ids[index]]
            else { return false }
            tableView.scrollRowToVisible(index)
            onToggleThread?(thread, false)
            return true
        }

        /// Gives a row the text color a mailbox's Use Color in Message List would.
        func debugInjectRowColor(row: Int, _ color: NSColor) {
            guard row < ids.count else { return }
            rowColors[ids[row]] = color
            redrawRows([row])
        }

        var debugScrollView: NSScrollView? { tableView.enclosingScrollView }

        /// The selection drawn as in a focused list in the key window (as the table sets it then).
        func debugEmphasize() {
            tableView.enumerateAvailableRowViews { rowView, _ in rowView.isEmphasized = true }
            tableView.displayIfNeeded()
        }

        /// Puts the first row that's unread ("unread"), has attachments ("attachment") or was replied to
        /// ("answered") at the top of the list; its row. "top": the list's first row.
        @discardableResult
        func debugScrollToFirst(_ kind: String) -> Int? {
            let index = kind == "top" ? 0 : ids.indices.first { index in
                guard let row = row(at: index) else { return false }
                switch kind {
                case "unread": return !row.isSeen
                case "attachment": return row.hasAttachment
                default: return row.isAnswered && row.isSeen
                }
            }
            guard let index, let scroll = tableView.enclosingScrollView else { return nil }
            let clip = scroll.contentView
            clip.scroll(to: NSPoint(x: 0, y: tableView.rect(ofRow: index).minY - clip.contentInsets.top))
            scroll.reflectScrolledClipView(clip)
            tableView.layoutSubtreeIfNeeded()
            return index
        }

        /// Selects the first read row (with replies, if `withReplies`); its row.
        func debugSelectRead(withReplies: Bool) -> Int? {
            guard let index = ids.indices.first(where: { index in
                guard let row = row(at: index), row.isSeen else { return false }
                return !withReplies || threadRows[row.id]?.hasReplies == true
            }) else { return nil }
            tableView.selectRowIndexes([index], byExtendingSelection: false)
            return index
        }

        /// Where each row's parts are: its views, and the cells it draws.
        func debugGeometry(rows: Range<Int>) -> [String] {
            rows.compactMap { index in
                guard index < ids.count, let rowView = tableView.rowView(atRow: index, makeIfNecessary: false) else { return nil }
                let views = rowView.subviews.map { "\(Swift.type(of: $0)) \(NSStringFromRect($0.frame))" }
                let cells = tableView.tableColumns.enumerated().filter { !$0.element.isHidden }.map { index, column in
                    "\(column.identifier.rawValue) \(NSStringFromRect(tableView.frameOfCell(atColumn: index, row: 0)))"
                }
                return "row \(index): views \(views) cells \(cells)"
            }
        }

        /// A plain click in the middle of a row's cell in `column`: logs what was hit and the selection.
        func debugClickCell(row index: Int, column identifier: String) {
            guard let window = tableView.window, index < ids.count,
                let column = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == identifier })
            else { return NSLog("MMJ cell click: no row \(index) or column \(identifier)") }
            tableView.scrollRowToVisible(index)
            window.layoutIfNeeded()
            let cell = tableView.frameOfCell(atColumn: column, row: index)
            let point = tableView.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)
            }
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp),
                let hit = window.contentView?.superview?.hitTest(point)
            else { return NSLog("MMJ cell click: no event") }
            let selection = selectedIDs
            NSApp.postEvent(up, atStart: false)
            window.sendEvent(down)  // as a click arrives
            NSLog("MMJ cell click row \(index) \(identifier) on \(Swift.type(of: hit)) (active \(NSApp.isActive), key \(window.isKeyWindow)): selection \(selection) → \(selectedIDs) (row \(ids[index]))")
        }

        /// Scrolls so `row` shows only its top half at the bottom edge.
        func debugCutOff(row: Int) {
            guard let span = rowSpan, let clip = tableView.enclosingScrollView?.contentView else { return }
            scrollClip(toY: clip.bounds.minY + (tableView.rect(ofRow: row).midY - span.bottom))
        }

        /// A row's top and bottom against where rows can be seen.
        func debugRowPlace(_ row: Int) -> String {
            let rect = tableView.rect(ofRow: row)
            return "row \(rect.minY)–\(rect.maxY), seen \(rowSpan.map { "\($0.top)–\($0.bottom)" } ?? "-")"
        }

        /// A click on a row's flag cell: mouse down sent to the view under it, mouse up queued for its
        /// tracking. Logs what was hit, the row's flag as shown and stored, and the selection.
        func debugClickFlag(row: Int, command: Bool) {
            guard let window = tableView.window, row < ids.count,
                let column = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == Column.flag.rawValue })
            else { return NSLog("MMJ flag click: no row \(row) or no flag column") }
            tableView.scrollRowToVisible(row)
            tableView.window?.layoutIfNeeded()
            let cell = tableView.frameOfCell(atColumn: column, row: row)
            let point = tableView.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: command ? [.command] : [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)
            }
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp),
                let hit = window.contentView?.superview?.hitTest(point)
            else { return NSLog("MMJ flag click: no event") }
            let id = ids[row], selection = selectedIDs
            let shown = { self.cache[id]?.isFlagged.description ?? "-" }
            let stored = { ((try? self.store.marks(ids: [id]))?.first?.flagged).map(\.description) ?? "-" }
            let before = "shown \(shown()), stored \(stored())"
            NSApp.postEvent(up, atStart: false)
            hit.mouseDown(with: down)
            NSLog("MMJ flag click row \(row) (message \(id)) on \(type(of: hit)): \(before) → shown \(shown()), stored \(stored()); selection \(selection) → \(selectedIDs)")
        }

        /// A click on the chevron of the first row with replies after `after`, as debugClickFlag clicks:
        /// logs what was hit, the selection and the row's fold before and after.
        func debugClickChevron(after: Int = -1) {
            guard let window = tableView.window,
                let index = ids.indices.first(where: { $0 > after && threadRows[ids[$0]]?.hasReplies == true }),
                let thread = threadRows[ids[index]],
                let column = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == threadColumn.rawValue })
            else { return NSLog("MMJ chevron click: no thread row") }
            tableView.scrollRowToVisible(index)
            window.layoutIfNeeded()
            let cell = tableView.frameOfCell(atColumn: column, row: index)
            let levels = min(thread.depth, max(0, Int((cell.width * 2 / 3 - 15) / 8)))
            let point = tableView.convert(NSPoint(x: cell.minX - 3 + CGFloat(levels) * 8 + 7, y: cell.midY), to: nil)
            func event(_ type: NSEvent.EventType) -> NSEvent? {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    eventNumber: 0, clickCount: 1, pressure: 1)
            }
            guard let down = event(.leftMouseDown), let up = event(.leftMouseUp),
                let hit = window.contentView?.superview?.hitTest(point)
            else { return NSLog("MMJ chevron click: no event") }
            let (selection, folded) = (selectedIDs, isFolded(thread))
            NSApp.postEvent(up, atStart: false)
            hit.mouseDown(with: down)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [self] in
                let now = threadRows[thread.id].map(isFolded)
                NSLog("MMJ chevron click row \(index) on \(Swift.type(of: hit)): folded \(folded) → \(now.map(String.init) ?? "-"); selection \(selection) → \(selectedIDs)")
            }
        }

        /// The context menu of a row as a right-click builds it; runs the item titled `run`, if any.
        /// The flag and the unread dot as drawn on a selected row of the focused list (emphasized): each
        /// cell rendered on the selection color, with its icon's commonest colors (the pixels, not the tint).
        var debugSelectedTints: String {
            func drawn(_ column: Column, _ image: NSImage?, _ color: NSColor, selected: Bool = true) -> String {
                let cell = DebugDrawingView(frame: NSRect(x: 0, y: 0, width: 16, height: 17))
                cell.appearance = tableView.effectiveAppearance
                let style = MessageRowDrawing.Style(font: Self.font(bold: false), color: .labelColor, emphasized: selected)
                cell.drawing = { view in MessageRowDrawing.draw(.icon(image, tint: color), in: view.bounds, style: style, view: view) }
                guard let rep = cell.bitmapImageRepForCachingDisplay(in: cell.bounds) else { return "-" }
                cell.cacheDisplay(in: cell.bounds, to: rep)
                var counts: [String: Int] = [:]
                for y in 0..<rep.pixelsHigh {
                    for x in 0..<rep.pixelsWide {
                        guard let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), c.alphaComponent > 0.9 else { continue }
                        counts[String(format: "%.0f,%.0f,%.0f", c.redComponent * 255, c.greenComponent * 255, c.blueComponent * 255), default: 0] += 1
                    }
                }
                return counts.sorted { $0.value > $1.value }.prefix(2).map { "\($0.key)×\($0.value)" }.joined(separator: " ")
            }
            return "selected: flag \(drawn(.flag, Self.rowFlag, .systemRed)), unread dot \(drawn(.unread, Self.unreadDot, .controlAccentColor)); "
                + "not selected: flag \(drawn(.flag, Self.rowFlag, .systemRed, selected: false))"
        }

        func debugContextMenu(row: Int, run: String?) -> [String] {
            let menu = NSMenu()
            fillContextMenu(menu, row: row)
            // "Item" runs an item, "Item>Sub" an item of its submenu.
            let path = run?.split(separator: ">").map(String.init) ?? []
            var item = path.first.flatMap { title in menu.items.first { $0.title == title } }
            if path.count > 1 { item = item?.submenu?.items.first { $0.title == path[1] } }
            if let item, let action = item.action { NSApp.sendAction(action, to: item.target, from: item) }
            return menu.items.map { item in
                // Greyed out as the menu would show it (its target's validation).
                let off = item.action != nil && (item.target as? NSMenuItemValidation)?.validateMenuItem(item) == false
                return item.isSeparatorItem ? "—" : item.title + (off ? " (off)" : "")
                    + (item.submenu.map { " [" + $0.items.map(\.title).joined(separator: ", ") + "]" } ?? "")
            }
        }
    #endif

    @objc private func showInFinderClicked(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? Int64 else { return }
        onShowInFinder?(id)
    }

    // MARK: Cells

    /// Unread in Bold, read in Regular, with proportional digits, as MailMate draws its lists
    /// (fitted by ink width at 1x: "Today" 36 vs 39 px, "12:33 PM" 54 px).
    private static func font(bold: Bool) -> NSFont { bold ? boldFont : regularFont }
    private static let regularFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .regular)
    private static let boldFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .bold)

    /// A header symbol in the header text's color, as MailMate draws them. Measured at 1x: dot 9 px,
    /// flag 10 × 11 px, paperclip 11 × 12 px.
    private static func headerSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))
        else { return nil }
        // Cropped to the glyph's ink: the symbol's own padding would get it clipped in a 16 pt column.
        let ink = inkBounds(of: symbol)
        // Drawn on demand, so the color follows the current appearance.
        return NSImage(size: ink.size, flipped: false) { rect in
            symbol.draw(at: NSPoint(x: -ink.minX, y: -ink.minY), from: .zero, operation: .sourceOver, fraction: 1)
            NSColor.headerTextColor.set()
            rect.fill(using: .sourceAtop)
            return true
        }
    }

    /// The part of an image that has ink, in points, found at 4× so it survives Retina drawing.
    static func inkBounds(of image: NSImage, integral: Bool = true) -> NSRect {
        let scale: CGFloat = 4
        let width = Int(image.size.width * scale), height = Int(image.size.height * scale)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return NSRect(origin: .zero, size: image.size) }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        guard let data = rep.bitmapData else { return NSRect(origin: .zero, size: image.size) }
        // Alpha read from the bytes (`colorAt` made an NSColor per pixel: milliseconds a symbol, and an
        // attachment row measures nine). Over 0.1 is over 25 of 255.
        let rowBytes = rep.bytesPerRow, pixelBytes = rep.bitsPerPixel / 8
        let alpha = rep.bitmapFormat.contains(.alphaFirst) ? 0 : pixelBytes - 1
        var minX = width, minY = height, maxX = -1, maxY = -1
        for y in 0..<height {
            let row = data + y * rowBytes
            for x in 0..<width where row[x * pixelBytes + alpha] > 25 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= 0 else { return NSRect(origin: .zero, size: image.size) }
        // Bitmap rows run top-down; image coordinates bottom-up. Whole points (by default), so the glyph
        // keeps its own pixel alignment.
        let rect = NSRect(
            x: CGFloat(minX) / scale, y: CGFloat(height - 1 - maxY) / scale,
            width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale)
        return integral ? rect.integral : rect
    }

    /// The unread dot: a 10 px circle, as MailMate draws it (measured at 1x).
    private static let unreadDot: NSImage = {
        let image = NSImage(size: NSSize(width: 10, height: 10), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(ovalIn: rect).fill()
            return true
        }
        image.isTemplate = true
        return image
    }()

    /// The flag in rows, as MailMate draws it (measured at 1x): about 11 × 13 px, rows 2–14 of the row,
    /// on whole pixels.
    /// The replied arrow in the status column, as MailMate draws it (measured at 1x): 14 × 12 px from
    /// 2 px below the row's top, in the text color.
    private static let repliedArrow: NSImage? = cellSymbol("arrowshape.turn.up.left.fill", pointSize: 13, top: 2, width: 16)

    /// A symbol in a cell-sized image, on whole pixels: centered across, `top` px below the cell's top.
    private static func cellSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight = .regular, top: CGFloat, width: CGFloat)
        -> NSImage?
    {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: weight))
        else { return nil }
        let ink = inkBounds(of: symbol, integral: false)
        let size = NSSize(width: width, height: 17)
        let shift = NSPoint(
            x: ((size.width - ink.width) / 2 - ink.minX).rounded(), y: (size.height - top - ink.maxY).rounded())
        let image = NSImage(size: size, flipped: false) { _ in
            symbol.draw(at: shift, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: Threads

    /// The column with the chevrons and indents: the first shown of From, To and Subject (Subject in the
    /// Correspondence pane, which has neither of the others).
    private var threadColumn: Column

    /// In a threaded list MailMate lines the From header up with the senders, past the chevrons.
    private func updateThreadHeader() {
        for column in Self.textColumns {
            guard let c = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(column.rawValue)) else { continue }
            let style = NSMutableParagraphStyle()
            style.firstLineHeadIndent = column == threadColumn && showsThreads ? 12 : 0
            style.lineBreakMode = .byTruncatingTail
            c.headerCell.attributedStringValue = NSAttributedString(string: column.title, attributes: [
                .paragraphStyle: style, .font: c.headerCell.font ?? NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
            ])
        }
        tableView.headerView?.needsDisplay = true
    }

    /// MailMate's From cell in a threaded list (measured at 1x): text 20 px past the column's left edge,
    /// 8 px further per level of replies, and an 8 × 5 px chevron 16 px before the text on every message
    /// with replies (drawn by `MessageRowDrawing`).
    private static let chevronDown = cellSymbol("chevron.down", pointSize: 9, weight: .semibold, top: 7, width: 14)
    private static let chevronRight = cellSymbol("chevron.right", pointSize: 9, weight: .semibold, top: 5, width: 14)

    /// As in MailMate's outline: → opens the selected message's replies; ← folds them, or, on a message
    /// with none showing, selects the message it replies to (so a second ← folds that one). Returns
    /// whether it acted.
    private func arrowKey(expand: Bool) -> Bool {
        guard showsThreads, let id = selectedID, let thread = threadRows[id] else { return false }
        if thread.hasReplies, isFolded(thread) == expand {
            onToggleThread?(thread, !expand)
            return true
        }
        guard !expand, thread.depth > 0, let row = ids.firstIndex(of: id),
            let parent = ids[..<row].lastIndex(where: { threadRows[$0]?.depth == thread.depth - 1 })
        else { return false }
        tableView.selectRowIndexes([parent], byExtendingSelection: false)
        tableView.scrollRowToVisible(parent)
        return true
    }

    /// The ink 3 px below the row's top, 26 px before the sender: a pixel lower than MailMate's, as the
    /// flag's weight is its cloth at the top (2 px down, the 12 px glyph looked high in the 17 px row).
    /// Drawn in red, whatever the row: a selected row whitens a template image whatever its tint, and
    /// MailMate's flag stays red there.
    private static let rowFlag = flagImage("flag.fill", accessibilityDescription: "Flagged", top: 2, color: .systemRed)
    /// MailMate's hollow flag on a folded thread with a flagged reply (measured at 1x): 12 × 13 px, rows
    /// 2–14 of the row counting its faint top edge (1 px lower than the flag as placed), across where the
    /// flag is.
    private static let replyFlag = flagImage("flag", accessibilityDescription: "Flagged reply", top: 2)

    private static func flagImage(_ name: String, accessibilityDescription: String, top: CGFloat, color: NSColor? = nil) -> NSImage? {
        var configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        if let color { configuration = configuration.applying(.init(paletteColors: [color])) }
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: accessibilityDescription)?
            .withSymbolConfiguration(configuration)
        else { return nil }
        let ink = inkBounds(of: symbol, integral: false)
        let size = NSSize(width: 16, height: 17)  // The flag column's cell.
        let shift = NSPoint(
            x: ((size.width - ink.width) / 2 - ink.minX).rounded() - 1, y: (size.height - top - ink.maxY).rounded())
        let image = NSImage(size: size, flipped: false) { _ in
            symbol.draw(at: shift, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.isTemplate = color == nil
        return image
    }

    /// The paperclip as MailMate draws it in rows (measured at 1x): 14 px, 2 px below the row's top,
    /// on whole pixels in a cell-sized image so centering can't blur it.
    private static let rowPaperclip: NSImage? = {
        guard let symbol = NSImage(systemSymbolName: "paperclip", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .regular))
        else { return nil }
        let ink = inkBounds(of: symbol, integral: false)
        let size = NSSize(width: 16, height: 17)  // The attachment column's cell.
        // Whole-pixel shift, centered across. Down from the top by 1 by the 4× ink box, which comes out
        // as MailMate's 2 px on screen (symbols snap to the pixel grid at 1x).
        let shift = NSPoint(
            x: ((size.width - ink.width) / 2 - ink.minX).rounded(), y: (size.height - 1 - ink.maxY).rounded())
        let image = NSImage(size: size, flipped: false) { _ in
            symbol.draw(at: shift, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.isTemplate = true
        return image
    }()

}

/// Header cell for the narrow icon columns: the symbol gets the whole cell, not the inset title area
/// (which would clip a 10 px flag in a 16 pt column).
final class IconHeaderCell: NSTableHeaderCell {
    override func titleRect(forBounds rect: NSRect) -> NSRect { rect }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        let size = attributedStringValue.size()
        // On whole pixels: half-pixel centering would blur the thin strokes.
        let origin = controlView.backingAlignedRect(
            NSRect(x: cellFrame.midX - size.width / 2, y: cellFrame.midY - size.height / 2, width: size.width, height: size.height),
            options: .alignAllEdgesNearest
        ).origin
        attributedStringValue.draw(at: origin)
    }
}

@MainActor
enum Formatters {
    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    /// "October 14, 2026 at 4:16 PM", as MailMate shows it (no weekday).
    private static let full: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .long
        f.timeStyle = .short
        return f
    }()

    /// "Today", "Yesterday", otherwise the short date.
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .none
        f.doesRelativeDateFormatting = true
        return f
    }()

    static func listDay(_ date: Date) -> String { day.string(from: date) }

    /// "5 minutes ago", "47 hours ago", "11 days ago", as MailMate's Correspondence pane shows dates:
    /// hours up to two days, then days; months and years for old mail.
    static func relative(_ date: Date, now: Date = Date()) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        func ago(_ n: Int, _ unit: String) -> String { "\(n) \(unit)\(n == 1 ? "" : "s") ago" }
        if seconds < 60 { return "Just now" }
        if seconds < 3600 { return ago(Int(seconds / 60), "minute") }
        if seconds < 48 * 3600 { return ago(Int(seconds / 3600), "hour") }
        let days = Int(seconds / 86400)
        if days < 60 { return ago(days, "day") }
        if days < 730 { return ago(days / 30, "month") }
        return ago(days / 365, "year")
    }

    static func listTime(_ date: Date) -> String { time.string(from: date) }

    static func fullDate(_ date: Date) -> String { full.string(from: date) }
}

extension MessageListViewController {
    @objc fileprivate func rowDoubleClicked(_ sender: Any?) {
        let row = tableView.clickedRow
        guard row >= 0, row < ids.count else { return }
        onOpen?(ids[row])
    }
}

/// The message table, passing ← and → to the list for collapsing and expanding threads, a click on a
/// row's flag cell, which flags or unflags that message, as in MailMate, and one on a thread's chevron.
final class MessageTableView: NSTableView {
    var onArrow: (Bool) -> Bool = { _ in false }
    var onFlagClick: (Int) -> Void = { _ in }
    /// A click on a row at a point: whether it was on the row's chevron (which opened or folded its thread).
    var onChevronClick: (Int, NSPoint) -> Bool = { _, _ in false }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point), column = column(at: point)
        // A thread's chevron only opens or folds it, as its button did: the selection stays.
        if row >= 0, onChevronClick(row, point) { return }
        // A plain click on a flag cell flags or unflags its message, then selects the row as any click
        // does; with ⌘ or ⇧ it only changes the selection.
        if row >= 0, column >= 0, tableColumns[column].identifier.rawValue == MessageListViewController.Column.flag.rawValue,
            event.modifierFlags.isDisjoint(with: [.command, .shift])
        {
            onFlagClick(row)
        }
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .leftArrow? where onArrow(false): return
        case .rightArrow? where onArrow(true): return
        default: super.keyDown(with: event)
        }
    }
}

/// The bar over a search result's list, as MailMate draws it (measured at 1x): 29 pt under the
/// toolbar's line (which covers its top point) and a 1 pt line, a little lighter than the list; the
/// search's symbol 9 pt in and its name 4 pt after it in bold 11 pt grey; outlined buttons 18 pt tall
/// with 4 pt corners, 6 pt down, 8 pt apart and 7 pt from the right. A custom search's conditions
/// follow in 25 pt rows (24 and a line) on the list's darker colour.
final class ResultBar: NSView {
    static let height: CGFloat = 31
    /// A button's title and action; no action shows it disabled (Details on a custom search).
    typealias Button = (title: String, action: (() -> Void)?)

    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var buttons: [OutlineButton] = []
    private var editor: NSView?
    private lazy var heightConstraint = heightAnchor.constraint(equalToConstant: Self.height)

    private static let background = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 40 / 255, green: 44 / 255, blue: 46 / 255, alpha: 1) : NSColor(white: 0.93, alpha: 1)
    }
    static let line = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 62 / 255, green: 65 / 255, blue: 66 / 255, alpha: 1) : NSColor(white: 0.82, alpha: 1)
    }
    /// The lines between the conditions' rows: MailMate's a little darker than the bar's.
    static let rowLine = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 56 / 255, green: 60 / 255, blue: 63 / 255, alpha: 1) : NSColor(white: 0.86, alpha: 1)
    }
    /// The conditions' rows: MailMate's show 11 darker than the bar.
    static let rowFill = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor(srgbRed: 32 / 255, green: 36 / 255, blue: 39 / 255, alpha: 1) : NSColor(white: 0.97, alpha: 1)
    }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        label.font = .systemFont(ofSize: 11, weight: .bold)
        label.textColor = .secondaryLabelColor
        icon.contentTintColor = .secondaryLabelColor
        icon.imageScaling = .scaleNone
        [icon, label].forEach(addSubview)
        heightConstraint.isActive = true
    }

    required init?(coder: NSCoder) { fatalError() }

    #if DEBUG
        var debugTitle: String { label.stringValue }
        var debugButtons: [String] { buttons.map { $0.isEnabled ? $0.title : "(\($0.title))" } }
        func debugClick(_ title: String) { buttons.first { $0.title == title && $0.isEnabled }?.onClick() }
    #endif

    /// `editor` (a search's conditions) goes below the title, as tall as it makes itself.
    func show(title: String, symbol: String, buttons specs: [Button], editor: NSView? = nil) {
        label.stringValue = title
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: symbol == "magnifyingglass" ? 11 : 12, weight: .regular))  // MailMate's 11 pt ink
        buttons.forEach { $0.removeFromSuperview() }
        buttons = specs.map { spec in
            let button = OutlineButton(title: spec.title)
            button.onClick = spec.action ?? {}
            button.isEnabled = spec.action != nil
            addSubview(button)
            return button
        }
        if editor !== self.editor {
            self.editor?.removeFromSuperview()
            if let editor { addSubview(editor) }
            self.editor = editor
        }
        editorResized()
        needsLayout = true
    }

    /// Follows the conditions' height (rows came or went).
    func editorResized() {
        heightConstraint.constant = editor.map { 30 + $0.frame.height } ?? Self.height
        needsLayout = true
    }

    override func layout() {
        super.layout()
        label.sizeToFit()
        // The symbol stands on the text's baseline and reaches its cap height, as MailMate's does.
        let size = icon.image?.size ?? .zero
        let ink = (icon.image?.alignmentRect ?? .zero)
        // Its ink from 9 pt in (the symbol has 1 pt of space either side), the text's 4 pt after it (the
        // label draws its text 2 pt in).
        icon.frame.size = size
        icon.frame.origin.x = 8
        label.frame.origin = NSPoint(x: 8 + ink.maxX - 1 + 4 - 2, y: ((29 - label.frame.height) / 2).rounded() + 1)
        let baseline = label.frame.minY + label.firstBaselineOffsetFromTop
        icon.frame.origin.y = (baseline - size.height + ink.minY).rounded() + 1
        var right = bounds.width - 7
        for button in buttons.reversed() {
            let width = button.intrinsicContentSize.width
            button.frame = NSRect(x: right - width, y: 6, width: width, height: 18)
            right -= width + 8
        }
        if let editor { editor.frame = NSRect(x: 0, y: 30, width: bounds.width, height: editor.frame.height) }
    }

    override func draw(_ dirtyRect: NSRect) {
        Self.background.setFill()
        bounds.fill()
        Self.line.setFill()
        NSRect(x: 0, y: 30, width: bounds.width, height: 1).fill()
    }
}

/// MailMate's small outlined buttons: SF 11 in the text color 7 pt from a grey 1 pt outline with 4 pt
/// corners, darker while pressed.
final class OutlineButton: NSView {
    var onClick: () -> Void = {}
    /// Disabled, its outline and title dim (MailMate's Details on a custom search) and it takes no clicks.
    var isEnabled = true {
        didSet { needsDisplay = true }
    }
    let title: String
    private var pressed = false {
        didSet { needsDisplay = true }
    }

    private static let font = NSFont.systemFont(ofSize: 11)
    /// MailMate's outline shows as 125 on the dark bar.
    private static let outline = NSColor(name: nil) {
        $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 108 / 255, alpha: 1) : NSColor(white: 0, alpha: 0.25)
    }

    init(title: String) {
        self.title = title
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil((title as NSString).size(withAttributes: [.font: Self.font]).width) + 14, height: 18)
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
        if pressed {
            NSColor.labelColor.withAlphaComponent(0.15).setFill()
            box.fill()
        }
        (isEnabled ? Self.outline : Self.outline.withAlphaComponent(0.45)).setStroke()
        box.lineWidth = 1
        box.stroke()
        let color = isEnabled ? NSColor.labelColor : NSColor.tertiaryLabelColor
        let text = NSAttributedString(string: title, attributes: [.font: Self.font, .foregroundColor: color])
        let size = text.size()
        text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2))
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        pressed = true
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            let inside = bounds.contains(convert(next.locationInWindow, from: nil))
            if next.type == .leftMouseUp {
                pressed = false
                if inside { onClick() }
                return
            }
            pressed = inside
        }
    }
}

#if DEBUG
    /// A view drawing what a closure draws (row parts drawn alone, for checks).
    final class DebugDrawingView: NSView {
        var drawing: (NSView) -> Void = { _ in }
        override var isFlipped: Bool { true }
        override func draw(_ dirtyRect: NSRect) { drawing(self) }
    }
#endif

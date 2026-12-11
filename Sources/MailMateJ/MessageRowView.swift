import AppKit

/// A message list row, drawn as one view. Each column's text and icons used to sit in a cell view of
/// their own, with a text field, an image view or the chevron's button in it: some 16 views a row,
/// hundreds a list. AppKit walks and restyles every one of them whenever a window's key state changes
/// (each tab switch, in both windows), so the rows draw what those views drew, where they drew it.
final class MessageRowView: NSTableRowView {
    enum Cell: Equatable {
        case text(String)
        /// The day at the cell's leading edge, the time at its trailing edge.
        case date(day: String, time: String)
        /// The thread's column: its text indented `depth` levels, after a chevron (nil: no replies).
        case thread(String, depth: Int, chevron: NSImage?)
        /// A symbol centered in the cell (nil: none). A template takes `tint`, white on an emphasized row.
        case icon(NSImage?, tint: NSColor)

        /// What it says, for accessibility.
        var text: String? {
            switch self {
            case .text(let text), .thread(let text, _, _): text
            case .date(let day, let time): "\(day) \(time)"
            case .icon: nil
            }
        }
    }

    struct Content: Equatable {
        /// By column identifier.
        var cells: [String: Cell] = [:]
        var font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        /// The row's mailbox color (Use Color in Message List), nil: the text color.
        var color: NSColor?
    }

    var content = Content() {
        didSet { if content != oldValue { drawing.needsDisplay = true } }
    }
    /// The table the row is in, whose columns place the cells.
    weak var table: NSTableView?
    /// Shared per-table column frame cache, invalidated when columns move, resize or toggle.
    weak var columnLayout: MessageRowColumnLayout?
    private let drawing = MessageRowDrawingView()

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        drawing.frame = bounds
        drawing.autoresizingMask = [.width, .height]
        addSubview(drawing)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Draws the cells again: the columns moved, changed width, or came or went.
    func redraw() { drawing.needsDisplay = true }

    // A key change sets every row's emphasis; only a row whose cells change style for it (a selected
    // one) draws them again.
    override var isEmphasized: Bool {
        get { super.isEmphasized }
        set {
            let before = interiorBackgroundStyle
            super.isEmphasized = newValue
            if interiorBackgroundStyle != before { drawing.needsDisplay = true }
        }
    }

    override var isSelected: Bool {
        get { super.isSelected }
        set {
            let before = interiorBackgroundStyle
            super.isSelected = newValue
            if interiorBackgroundStyle != before { drawing.needsDisplay = true }
        }
    }

    override func accessibilityLabel() -> String? {
        let shown = (table?.tableColumns ?? []).filter { !$0.isHidden }
        return shown.compactMap { content.cells[$0.identifier.rawValue]?.text }.joined(separator: ", ")
    }
}

/// Shared per-table column X/width cache so rows don't call `frameOfCell` + `convert` per cell on draw.
@MainActor
final class MessageRowColumnLayout {
    struct Entry {
        let id: String
        let minX: CGFloat
        let width: CGFloat
    }

    private var entries: [Entry]?
    private var cachedWidth: CGFloat = -1

    func invalidate() { entries = nil }

    func columns(for table: NSTableView, in view: NSView) -> [Entry] {
        let width = table.bounds.width
        if let entries, cachedWidth == width { return entries }
        var built: [Entry] = []
        built.reserveCapacity(table.tableColumns.count)
        for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
            let frame = MessageRowDrawing.cellFrame(column: index, in: table, view: view)
            built.append(Entry(id: column.identifier.rawValue, minX: frame.minX, width: frame.width))
        }
        entries = built
        cachedWidth = width
        return built
    }
}

/// The row's cells, drawn over its background and selection.
private final class MessageRowDrawingView: NSView {
    override var isFlipped: Bool { true }

    /// Clicks go to the row, and on to the table, as they went past the cells' labels.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let row = superview as? MessageRowView, let table = row.table else { return }
        let emphasized = row.interiorBackgroundStyle == .emphasized
        let style = MessageRowDrawing.Style(
            font: row.content.font, color: emphasized ? .alternateSelectedControlTextColor : row.content.color ?? .labelColor,
            emphasized: emphasized)
        if let layout = row.columnLayout {
            let y = bounds.minY
            let height = bounds.height
            for entry in layout.columns(for: table, in: self) {
                guard let cell = row.content.cells[entry.id] else { continue }
                let frame = NSRect(x: entry.minX, y: y, width: entry.width, height: height)
                // A chevron reaches 3 pt past its cell's leading edge.
                guard frame.insetBy(dx: -4, dy: 0).intersects(dirtyRect) else { continue }
                MessageRowDrawing.draw(cell, in: frame, style: style, view: self)
            }
            return
        }
        for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
            guard let cell = row.content.cells[column.identifier.rawValue] else { continue }
            let frame = MessageRowDrawing.cellFrame(column: index, in: table, view: self)
            // A chevron reaches 3 pt past its cell's leading edge.
            guard frame.insetBy(dx: -4, dy: 0).intersects(dirtyRect) else { continue }
            MessageRowDrawing.draw(cell, in: frame, style: style, view: self)
        }
    }
}

/// How a row's cells are drawn: where the cell views had their text fields, image views and chevron
/// (as measured from them), in their fonts and colors.
@MainActor
enum MessageRowDrawing {
    struct Style {
        let font: NSFont
        let color: NSColor
        let emphasized: Bool
    }

    /// A column's cell in a row, in `view` (a row's full height): the column less half the spacing on
    /// each side, where the table put its cell views.
    static func cellFrame(column: Int, in table: NSTableView, view: NSView) -> NSRect {
        let cell = table.frameOfCell(atColumn: column, row: 0)
        var frame = view.convert(cell, from: table)
        frame.origin.y = view.bounds.minY
        frame.size.height = view.bounds.height
        return frame
    }

    /// Thread levels shown: 8 pt a level, until the text would start past two thirds of the column.
    /// Deeper replies line up there, so their subject and chevron still show.
    static func threadLevels(depth: Int, width: CGFloat) -> Int {
        min(depth, max(0, Int((width * 2 / 3 - 15) / 8)))
    }

    /// The chevron's place in a thread cell: 14 pt wide from 3 pt before the cell, 8 pt on a level.
    static func chevronFrame(in cell: NSRect, depth: Int) -> NSRect {
        let indent = CGFloat(threadLevels(depth: depth, width: cell.width)) * 8
        return NSRect(x: cell.minX - 3 + indent, y: cell.minY, width: 14, height: cell.height)
    }

    static func draw(_ cell: MessageRowView.Cell, in frame: NSRect, style: Style, view: NSView) {
        switch cell {
        case .text(let text):
            drawText(text, style: style, in: textFrame(x: frame.minX, width: frame.width, cell: frame, font: style.font, view: view), view: view)
        case .date(let day, let time):
            // Each as wide as its label was, the time against the trailing edge, 2 pt clear of the day.
            let scale = view.window?.backingScaleFactor ?? 2
            let timeWidth = labelWidth(time, font: style.font, scale: scale)
            let timeX = frame.maxX - timeWidth
            let dayWidth = min(labelWidth(day, font: style.font, scale: scale), max(0, timeX - 2 - frame.minX))
            drawText(
                day, style: style, lineBreak: .byClipping, truncates: false,
                in: textFrame(x: frame.minX, width: dayWidth, cell: frame, font: style.font, view: view), view: view)
            drawText(
                time, style: style, lineBreak: .byClipping, alignment: .right, truncates: false,
                in: textFrame(x: timeX, width: timeWidth, cell: frame, font: style.font, view: view), view: view)
        case .thread(let text, let depth, let chevron):
            let indent = CGFloat(threadLevels(depth: depth, width: frame.width)) * 8
            if let chevron {
                let tint: NSColor = style.emphasized ? .alternateSelectedControlTextColor : .secondaryLabelColor
                drawIcon(chevron, tint: tint, centeredIn: chevronFrame(in: frame, depth: depth), view: view)
            }
            drawText(
                text, style: style, truncates: false,
                in: textFrame(x: frame.minX + 13 + indent, width: frame.width - 13 - indent, cell: frame, font: style.font, view: view),
                view: view)
        case .icon(let image, let tint):
            guard let image else { return }
            drawIcon(image, tint: style.emphasized ? .alternateSelectedControlTextColor : tint, centeredIn: frame, view: view)
        }
    }

    // MARK: Text

    /// A label's own cell (as `NSTextField(labelWithString:)` makes it), so the text is drawn as the
    /// labels drew it: the same insets, truncation and rendering.
    private static let label: NSTextFieldCell = {
        let field = NSTextField(labelWithString: "")
        return field.cell?.copy() as? NSTextFieldCell ?? NSTextFieldCell(textCell: "")
    }()
    private static let labelAlignment = label.alignment
    private static var heights: [NSFont: CGFloat] = [:]

    private struct LabelWidthKey: Hashable {
        let text: String
        let font: NSFont
        let scale: Int
    }
    private static var labelWidths: [LabelWidthKey: CGFloat] = [:]

    /// The label's frame (a label reaches 2 pt past the place its text lines up with on each side, which
    /// the frames here include): its own height, centered in the row as the labels were.
    private static func textFrame(x: CGFloat, width: CGFloat, cell: NSRect, font: NSFont, view: NSView) -> NSRect {
        let height: CGFloat
        if let known = heights[font] {
            height = known
        } else {
            label.font = font
            label.stringValue = "Xy"
            let scale = view.window?.backingScaleFactor ?? 2
            height = (label.cellSize.height * scale).rounded(.up) / scale
            heights[font] = height
        }
        return view.backingAlignedRect(
            NSRect(x: x, y: cell.minY + (cell.height - height) / 2, width: max(0, width), height: height),
            options: .alignAllEdgesNearest)
    }

    /// A label's width for the text: what its text takes, on whole pixels.
    private static func labelWidth(_ text: String, font: NSFont, scale: CGFloat) -> CGFloat {
        let key = LabelWidthKey(text: text, font: font, scale: Int((scale * 100).rounded()))
        if let cached = labelWidths[key] { return cached }
        label.font = font
        label.lineBreakMode = .byClipping
        label.stringValue = text
        let width = (label.cellSize.width * scale).rounded(.up) / scale
        if labelWidths.count >= 512 { labelWidths.removeAll(keepingCapacity: true) }
        labelWidths[key] = width
        return width
    }

    private static func drawText(
        _ text: String, style: Style, lineBreak: NSLineBreakMode = .byTruncatingTail, alignment: NSTextAlignment? = nil,
        truncates: Bool = true, in frame: NSRect, view: NSView
    ) {
        guard frame.width > 0 else { return }
        label.font = style.font
        label.textColor = style.color
        label.lineBreakMode = lineBreak
        label.truncatesLastVisibleLine = truncates
        label.alignment = alignment ?? labelAlignment
        label.backgroundStyle = style.emphasized ? .emphasized : .normal
        label.stringValue = text
        label.draw(withFrame: frame, in: view)
    }

    // MARK: Icons

    private struct TintedIconKey: Hashable {
        let image: ObjectIdentifier
        let tint: NSColor
        let appearance: NSAppearance.Name
        let flipped: Bool
        let scale: Int
    }
    private static var tintedIcons: [TintedIconKey: CGImage] = [:]
    private static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let systemColorsObserver: NSObjectProtocol = {
        NotificationCenter.default.addObserver(forName: NSColor.systemColorsDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { tintedIcons.removeAll(keepingCapacity: true) }
        }
    }()

    /// Pre-renders a template icon into a tinted `CGImage` once per (image, tint, appearance, flip, scale),
    /// avoiding both `beginTransparencyLayer` offscreen passes and per-draw color-space / `NSImage` overhead.
    private static func tintedIcon(_ image: NSImage, tint: NSColor, view: NSView, scale: CGFloat) -> CGImage? {
        _ = systemColorsObserver
        let flipped = view.isFlipped
        let key = TintedIconKey(
            image: ObjectIdentifier(image),
            tint: tint,
            appearance: view.effectiveAppearance.name,
            flipped: flipped,
            scale: Int((scale * 100).rounded()))
        if let cached = tintedIcons[key] { return cached }
        guard let resolved = tint.usingColorSpace(.sRGB) else { return nil }
        let size = image.size
        let pxW = max(1, Int((size.width * scale).rounded(.up)))
        let pxH = max(1, Int((size.height * scale).rounded(.up)))
        guard let ctx = CGContext(
            data: nil, width: pxW, height: pxH, bitsPerComponent: 8, bytesPerRow: 0,
            space: srgb, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        if flipped {
            ctx.translateBy(x: 0, y: size.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        let bounds = NSRect(origin: .zero, size: size)
        image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        resolved.set()
        bounds.fill(using: .sourceIn)
        NSGraphicsContext.restoreGraphicsState()
        guard let cgImage = ctx.makeImage() else { return nil }
        if tintedIcons.count >= 256 { tintedIcons.removeAll(keepingCapacity: true) }
        tintedIcons[key] = cgImage
        return cgImage
    }

    /// An image at its own size, centered in `frame` as an image view or an image-only button places it;
    /// a template in `tint`, as their content tint colors it: the tint's own alpha kept (the text colors
    /// are partly clear: black at 85% for labels, 50% for the chevrons on light rows).
    private static func drawIcon(_ image: NSImage, tint: NSColor, centeredIn frame: NSRect, view: NSView) {
        let size = image.size
        let rect = NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height)
        guard image.isTemplate else {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        guard let context = NSGraphicsContext.current?.cgContext else {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        let scale = view.window?.backingScaleFactor ?? 2
        if let cgImage = tintedIcon(image, tint: tint, view: view, scale: scale) {
            context.draw(cgImage, in: rect)
            return
        }
        context.saveGState()
        context.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        tint.set()
        rect.fill(using: .sourceIn)
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

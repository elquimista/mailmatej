import AppKit
import MailStore

/// A mailbox's icon color, as MailMate's Color menu sets it.
enum MailboxColor: Equatable {
    case accent
    case text
    /// The symbol's own colors, where it has them.
    case multicolor
    case system(String)
    case custom(NSColor)

    /// MailMate's System Colors, in its order: the stored name and the menu title.
    static let systemColors: [(name: String, title: String)] = [
        ("red", "Red"), ("green", "Green"), ("blue", "Blue"), ("orange", "Orange"), ("yellow", "Yellow"),
        ("brown", "Brown"), ("pink", "Pink"), ("purple", "Purple"), ("teal", "Teal"), ("indigo", "Indigo"),
        ("mint", "Mint"), ("cyan", "Cyan"), ("gray", "Gray"),
    ]

    static func systemColor(_ name: String) -> NSColor? {
        switch name {
        case "red": .systemRed
        case "green": .systemGreen
        case "blue": .systemBlue
        case "orange": .systemOrange
        case "yellow": .systemYellow
        case "brown": .systemBrown
        case "pink": .systemPink
        case "purple": .systemPurple
        case "teal": .systemTeal
        case "indigo": .systemIndigo
        case "mint": .systemMint
        case "cyan": .systemCyan
        case "gray": .systemGray
        default: nil
        }
    }

    /// The tint for the icon; nil for multicolor (the symbol draws its own colors).
    var tint: NSColor? {
        switch self {
        case .accent: .controlAccentColor
        case .text: .labelColor
        case .multicolor: nil
        case .system(let name): Self.systemColor(name) ?? .controlAccentColor
        case .custom(let color): color
        }
    }

    fileprivate var stored: String {
        switch self {
        case .accent: "accent"
        case .text: "text"
        case .multicolor: "multicolor"
        case .system(let name): "system:" + name
        case .custom(let color):
            "custom:" + [\.redComponent, \.greenComponent, \.blueComponent].map { (part: KeyPath<NSColor, CGFloat>) in
                String(format: "%.4f", (color.usingColorSpace(.sRGB) ?? color)[keyPath: part])
            }.joined(separator: ",")
        }
    }

    fileprivate init?(stored: String) {
        switch stored {
        case "accent": self = .accent
        case "text": self = .text
        case "multicolor": self = .multicolor
        case let s where s.hasPrefix("system:"): self = .system(String(s.dropFirst(7)))
        case let s where s.hasPrefix("custom:"):
            let parts = s.dropFirst(7).split(separator: ",").compactMap { Double($0) }
            guard parts.count == 3 else { return nil }
            self = .custom(NSColor(srgbRed: parts[0], green: parts[1], blue: parts[2], alpha: 1))
        default: return nil
        }
    }
}

/// Mailbox colors by sidebar key, kept in the app's preferences.
enum MailboxColors {
    static let didChange = Notification.Name("MailboxColorsDidChange")
    /// Set to `true` in `didChange` userInfo when list text colors may have changed.
    static let listAffectedKey = "listAffected"
    static let defaultsKey = "MailboxColors"

    private static let colorsCache = Locked<[String: String]?>(nil)
    private static let listCache = Locked<[String]?>(nil)

    static func invalidateCache() {
        colorsCache.withLock { $0 = nil }
        listCache.withLock { $0 = nil }
    }

    private static func storedColors() -> [String: String] {
        colorsCache.withLock { cached in
            if let cached { return cached }
            let loaded = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
            cached = loaded
            return loaded
        }
    }

    /// The color chosen for a mailbox or source, or nil for its default (accent, as in MailMate).
    static func color(for key: String) -> MailboxColor? {
        storedColors()[key].flatMap(MailboxColor.init(stored:))
    }

    // MARK: Use Color in Message List

    static let listDefaultsKey = "MailboxColorsInList"

    /// Mailboxes whose messages show their text in the mailbox's color, in the order they were set.
    static var listColoredKeys: [String] {
        listCache.withLock { cached in
            if let cached { return cached }
            let loaded = UserDefaults.standard.stringArray(forKey: listDefaultsKey) ?? []
            cached = loaded
            return loaded
        }
    }

    static func usesColorInList(_ key: String) -> Bool { listColoredKeys.contains(key) }

    static func setUsesColorInList(_ on: Bool, for key: String) {
        var keys = listColoredKeys.filter { $0 != key }
        if on { keys.append(key) }
        UserDefaults.standard.set(keys, forKey: listDefaultsKey)
        listCache.withLock { $0 = keys }
        NotificationCenter.default.post(name: didChange, object: nil, userInfo: [listAffectedKey: true])
    }

    /// The list each sidebar mailbox shows, and the mailbox it sits inside, by key (kept current by the
    /// sidebar).
    nonisolated(unsafe) static var scopes: [String: MessageScope] = [:]
    nonisolated(unsafe) static var parents: [String: String] = [:]

    /// Whether `key` is `viewing` or sits somewhere inside it in the sidebar.
    private static func isWithin(_ key: String, _ viewing: String) -> Bool {
        var current: String? = key
        var steps = 0
        while let k = current, steps < 64 {
            if k == viewing { return true }
            current = parents[k]
            steps += 1
        }
        return false
    }

    /// Pre-resolved `(scope, color)` queries for `viewing`, innermost first, computed on main from cached
    /// sidebar metadata so `resolveListColors` can run off the main thread without touching main-only maps.
    static func listColorQueries(viewing: String?) -> [(scope: MessageScope, color: NSColor)] {
        guard let viewing else { return [] }
        let colored = listColoredKeys
        guard !colored.isEmpty else { return [] }
        func depth(_ key: String) -> Int {
            var n = 0
            var k = key
            while let parent = parents[k], n < 64 { k = parent; n += 1 }
            return n
        }
        let keys = colored.filter { isWithin($0, viewing) }.sorted { depth($0) > depth($1) }
        var queries: [(scope: MessageScope, color: NSColor)] = []
        queries.reserveCapacity(keys.count)
        for key in keys {
            guard let scope = scopes[key], let chosen = color(for: key), chosen != .accent else { continue }
            queries.append((scope, chosen.tint ?? .labelColor))
        }
        return queries
    }

    /// Evaluates pre-resolved color queries against `store` (safe to call off the main thread).
    static func resolveListColors(
        for ids: [Int64], store: MailStore, queries: [(scope: MessageScope, color: NSColor)]
    ) -> [Int64: NSColor] {
        guard !queries.isEmpty, !ids.isEmpty else { return [:] }
        var colors: [Int64: NSColor] = [:]
        var left = ids
        for query in queries {
            guard !left.isEmpty, let inList = try? store.ids(left, in: query.scope), !inList.isEmpty else { continue }
            for id in inList { colors[id] = query.color }
            let hit = Set(inList)
            left.removeAll { hit.contains($0) }
        }
        return colors
    }

    /// The text color of each of these messages, in the list of the mailbox `viewing`, that is in a
    /// mailbox using its color in the message list: that mailbox itself or one inside it (a color shows
    /// only in lists containing its mailbox). A message in several gets the innermost one's.
    static func listColors(for ids: [Int64], store: MailStore, viewing: String?) -> [Int64: NSColor] {
        resolveListColors(for: ids, store: store, queries: listColorQueries(viewing: viewing))
    }

    static func set(_ color: MailboxColor, for key: String) {
        var all = storedColors()
        all[key] = color.stored
        UserDefaults.standard.set(all, forKey: defaultsKey)
        colorsCache.withLock { $0 = all }
        NotificationCenter.default.post(name: didChange, object: nil, userInfo: [listAffectedKey: usesColorInList(key)])
    }

    /// Puts a mailbox's icon in its color (the accent when none was chosen): `image` gets the
    /// multicolor configuration where needed.
    @MainActor
    static func style(_ imageView: NSImageView, key: String, symbol: String) {
        let image = MailboxSymbols.symbol(for: key).flatMap { MailboxSymbols.image($0) } ?? MailboxSymbols.image(symbol)
        switch color(for: key) {
        case .multicolor?:
            imageView.image = image?.withSymbolConfiguration(multicolor)
            imageView.contentTintColor = nil
        case .accent?, nil:
            imageView.image = image
            imageView.contentTintColor = .controlAccentColor
        case let chosen?:
            // Drawn into the image (not a tint), so it keeps its color on a selected row, as in MailMate.
            imageView.image = image.map { tinted($0, chosen.tint ?? .labelColor) }
            imageView.contentTintColor = nil
        }
    }

    /// A mailbox's icon for menus: its chosen symbol in black and white (a template, so it turns white
    /// on a highlighted row), as MailMate's menus show it; only the sidebar shows colors.
    static func menuImage(key: String, symbol: String) -> NSImage? {
        MailboxSymbols.symbol(for: key).flatMap { MailboxSymbols.menuImage($0) } ?? MailboxSymbols.menuImage(symbol)
    }

    /// A symbol filled with a color, as a plain (non-template) image the selection doesn't recolor.
    /// Drawn on demand, so dynamic colors follow the appearance.
    static func tinted(_ symbol: NSImage, _ color: NSColor) -> NSImage {
        let image = NSImage(size: symbol.size, flipped: false) { rect in
            symbol.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        image.isTemplate = false
        image.alignmentRect = symbol.alignmentRect
        return image
    }

    /// The symbol's own colors; a symbol without any is drawn in the text color (not plain black).
    static var multicolor: NSImage.SymbolConfiguration {
        NSImage.SymbolConfiguration(hierarchicalColor: .labelColor).applying(.preferringMulticolor())
    }

    // MARK: Menu swatches

    /// A swatch drawn in a 13 pt square, in an image one point taller: a menu row (22 pt) centers a
    /// 13 pt image on a half point, which cut off the circles' top or bottom; 14 pt sits on whole points.
    private static func swatchImage(width: CGFloat = 13, _ draw: @escaping (NSRect) -> Void) -> NSImage {
        NSImage(size: NSSize(width: width, height: 14), flipped: false) { _ in
            draw(NSRect(x: 0, y: 1, width: width, height: 13))
            return true
        }
    }

    /// MailMate's swatch (measured at 1x): a 13 pt ring, 1 pt wide, around a 9 pt dot, both in the color.
    static func swatch(_ color: @escaping () -> NSColor) -> NSImage {
        swatchImage { rect in
            color().set()
            let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
            ring.lineWidth = 1
            ring.stroke()
            NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2)).fill()
        }
    }

    /// Custom…: a dashed ring around a grey dot.
    static let customSwatch = swatchImage { rect in
        NSColor.labelColor.withAlphaComponent(0.8).set()
        let ring = NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5))
        ring.lineWidth = 1
        ring.setLineDash([1.5, 1], count: 2, phase: 0)
        ring.stroke()
        NSColor.systemGray.withAlphaComponent(0.9).set()
        NSBezierPath(ovalIn: rect.insetBy(dx: 2.5, dy: 2.5)).fill()
    }

    /// Multicolor: seven dots, one in the middle and six around it.
    static let multicolorSwatch = swatchImage(width: 15) { rect in
        let colors: [NSColor] = [.systemRed, .systemOrange, .systemPurple, .systemYellow, .systemBlue, .white]
        let center = NSPoint(x: rect.midX, y: rect.midY)
        let dot: CGFloat = 4.2
        for (i, color) in colors.enumerated() {
            let angle = CGFloat(i) * .pi / 3 + .pi / 3
            let p = NSPoint(x: center.x + cos(angle) * 4.4, y: center.y + sin(angle) * 4.4)  // within the 13 pt square
            color.set()
            NSBezierPath(ovalIn: NSRect(x: p.x - dot / 2, y: p.y - dot / 2, width: dot, height: dot)).fill()
        }
        NSColor.systemGreen.set()
        NSBezierPath(ovalIn: NSRect(x: center.x - dot / 2, y: center.y - dot / 2, width: dot, height: dot)).fill()
    }
}

/// Mailbox symbols chosen with MailMate's Symbol menu, by sidebar key, kept in the app's preferences.
enum MailboxSymbols {
    static let defaultsKey = "MailboxSymbols"

    /// MailMate's Symbol menu choices, in its order: the menu title and the SF Symbol.
    static let presets: [(title: String, symbol: String)] = [
        ("Calendar", "calendar"), ("Calendar with Badge", "calendar.badge.exclamationmark"),
        ("Envelope", "envelope"), ("Envelope with Badge", "envelope.badge"), ("Flag", "flag"),
        ("Folder", "folder"), ("Folder for Person", "folder.badge.person.crop"),
        ("List", "list.bullet.rectangle"), ("Star", "star"), ("Tag", "tag"),
    ]

    /// Sources' symbols, drawn here (`image`), as MailMate picks one by provider: Gmail's G, Fastmail's
    /// mark, Yahoo's Y!, AOL's A., Outlook's O, iCloud's cloud, and SF's network globe for the rest.
    static let gmail = "mailmatej.gmail"
    static let fastmail = "mailmatej.fastmail"
    static let yahoo = "mailmatej.yahoo"
    static let aol = "mailmatej.aol"
    static let outlook = "mailmatej.outlook"
    static let icloud = "mailmatej.icloud"
    static let yandex = "mailmatej.yandex"
    static let network = "mailmatej.network"
    /// Each one's size in the sidebar, in points square (see `sourceImage`), and how it's drawn.
    private static let drawings: [String: (size: CGFloat, draw: @Sendable (CGFloat) -> Void)] = [
        gmail: (12, drawG), fastmail: (13, drawFastmail), yahoo: (13, drawYahoo),
        aol: (13, drawAOL), outlook: (13, drawOutlook), icloud: (13, drawICloud),
        yandex: (13, drawYandex), network: (13, drawNetwork),
    ]
    static var drawn: Set<String> { Set(drawings.keys) }

    /// A source's symbol: Gmail's G, Yahoo's Y!, AOL's A., Outlook's O, iCloud's Apple logo, Yandex's
    /// Y-in-circle, Fastmail's mark for an account on its servers (fastmail.com or messagingengine.com,
    /// as MailMate tells them), else the network globe.
    static func symbol(for account: AccountRecord) -> String {
        if account.isGmail { return gmail }
        if account.isYahoo { return yahoo }
        if account.isAOL { return aol }
        if account.isOutlook { return outlook }
        if account.isICloud { return icloud }
        if account.isYandex { return yandex }
        let host = URL(string: account.sessionURL)?.host?.lowercased() ?? ""
        let onFastmail = ["fastmail.com", "messagingengine.com"].contains { host == $0 || host.hasSuffix("." + $0) }
        return onFastmail ? fastmail : network
    }

    /// A symbol by name: an SF Symbol, or one drawn here at `scale` times its sidebar size (`sidebar`:
    /// placed as the sidebar wants it, see `sourceImage`; else alone in its square).
    static func image(_ name: String, scale: CGFloat = 1, sidebar: Bool = true) -> NSImage? {
        guard let drawing = drawings[name] else { return NSImage(systemSymbolName: name, accessibilityDescription: nil) }
        return sourceImage(drawing.size, scale, sidebar, drawing.draw)
    }

    /// A symbol for a menu item. A menu shows at most 12 pt of an image's height (the 13 pt ones lost
    /// an edge), so drawn ones are that tall at most, centred.
    static func menuImage(_ name: String) -> NSImage? {
        image(name, scale: drawings[name].map { 12 / $0.size } ?? 1, sidebar: false)
    }

    /// A source's symbol, `size` points square in the sidebar. MailMate's G is 12 pt beside the 13 pt
    /// name, a point beyond its ascenders above and below (measured at 1x); the network globe, and
    /// Fastmail's mark with it, are a point bigger, as MailMate's globe. A template, so it takes the row's
    /// tint. For the sidebar the image is 16 pt wide, the symbol ending 3 pt from its right: centred in
    /// the sidebar's 18 pt icon column, the symbol ends 9 pt before the name, as MailMate's do.
    private static func sourceImage(
        _ size: CGFloat, _ scale: CGFloat, _ sidebar: Bool, _ draw: @escaping @Sendable (CGFloat) -> Void
    ) -> NSImage {
        let width = sidebar ? 16 : size, left = sidebar ? 13 - size : 0
        let image = NSImage(size: NSSize(width: width * scale, height: size * scale), flipped: false) { _ in
            NSGraphicsContext.current?.cgContext.translateBy(x: left * scale, y: 0)
            draw(size * scale)
            return true
        }
        image.isTemplate = true
        return image
    }

    /// A G: a ring a fifth as thick, heavier than the SF Symbols around it (as MailMate's), open at the
    /// upper right, and a bar from its middle to the right edge, 2 pt at 12 pt so it sits on the pixel grid.
    private static func drawG(_ size: CGFloat) {
        let ring = size / 5
        let center = NSPoint(x: size / 2, y: size / 2)
        let arc = NSBezierPath()
        arc.appendArc(withCenter: center, radius: (size - ring) / 2, startAngle: 45, endAngle: 0)
        arc.lineWidth = ring
        NSColor.black.set()
        arc.stroke()
        NSRect(x: center.x, y: center.y - size / 12, width: size / 2, height: size / 6).fill()
    }

    /// Fastmail's mark in one color, simplified to read at this size: a thin ring around an envelope
    /// notched at the top to its middle. The envelope's edges are on whole points.
    private static func drawFastmail(_ size: CGFloat) {
        let ring = size * 1.25 / 12
        let center = NSPoint(x: size / 2, y: size / 2)
        let circle = NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: ring / 2, dy: ring / 2))
        circle.lineWidth = ring
        NSColor.black.set()
        circle.stroke()
        let left = (size / 4).rounded(), right = size - left
        let bottom = (size * 0.3).rounded(), top = size - bottom
        let envelope = NSBezierPath()
        envelope.move(to: NSPoint(x: left, y: top))
        envelope.line(to: NSPoint(x: center.x, y: (top + bottom) / 2))
        envelope.line(to: NSPoint(x: right, y: top))
        envelope.line(to: NSPoint(x: right, y: bottom))
        envelope.line(to: NSPoint(x: left, y: bottom))
        envelope.close()
        envelope.fill()
    }

    /// Yahoo's Y! mark simplified for a 12 pt template sidebar icon: a bold Y with a small dot beside it.
    private static func drawYahoo(_ size: CGFloat) {
        let stroke = size / 5.5
        let path = NSBezierPath()
        path.lineWidth = stroke
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        let yMidX = size * 0.38
        let yTop = size * 0.85
        let yFork = size * 0.44
        let yBottom = size * 0.14
        path.move(to: NSPoint(x: size * 0.12, y: yTop))
        path.line(to: NSPoint(x: yMidX, y: yFork))
        path.line(to: NSPoint(x: size * 0.64, y: yTop))
        path.move(to: NSPoint(x: yMidX, y: yFork))
        path.line(to: NSPoint(x: yMidX, y: yBottom))
        NSColor.black.set()
        path.stroke()
        // The exclamation mark tilted slightly right.
        let bang = NSBezierPath()
        bang.lineWidth = stroke * 0.88
        bang.lineCapStyle = .round
        bang.move(to: NSPoint(x: size * 0.87, y: yTop))
        bang.line(to: NSPoint(x: size * 0.78, y: size * 0.42))
        bang.stroke()
        let dotR = stroke * 0.52
        NSBezierPath(ovalIn: NSRect(x: size * 0.75 - dotR, y: size * 0.18 - dotR, width: dotR * 2, height: dotR * 2)).fill()
    }

    /// AOL's A. mark simplified for a 12 pt template sidebar icon: a bold A with a trailing period.
    private static func drawAOL(_ size: CGFloat) {
        let stroke = size / 5.8
        let path = NSBezierPath()
        path.lineWidth = stroke
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.move(to: NSPoint(x: size * 0.10, y: size * 0.15))
        path.line(to: NSPoint(x: size * 0.37, y: size * 0.85))
        path.line(to: NSPoint(x: size * 0.64, y: size * 0.15))
        path.move(to: NSPoint(x: size * 0.20, y: size * 0.38))
        path.line(to: NSPoint(x: size * 0.54, y: size * 0.38))
        NSColor.black.set()
        path.stroke()
        let dotR = stroke * 0.52
        NSBezierPath(ovalIn: NSRect(x: size * 0.86 - dotR, y: size * 0.18 - dotR, width: dotR * 2, height: dotR * 2)).fill()
    }

    /// Outlook's modern mark: a letter card rising out of a wide landscape envelope with the overlapping
    /// square 'O' badge on the bottom-left.
    private static func drawOutlook(_ size: CGFloat) {
        NSColor.black.set()
        let stroke = max(1, size * 0.078)
        let cardRect = NSRect(x: size * 0.26, y: size * 0.44, width: size * 0.62, height: size * 0.46)
        let card = NSBezierPath(roundedRect: cardRect, xRadius: size * 0.07, yRadius: size * 0.07)
        card.lineWidth = stroke
        card.stroke()

        let envRect = NSRect(x: size * 0.20, y: size * 0.08, width: size * 0.76 - stroke / 2, height: size * 0.52)
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            NSBezierPath(roundedRect: envRect, xRadius: size * 0.08, yRadius: size * 0.08).fill()
            ctx.restoreGState()
        }
        let env = NSBezierPath(roundedRect: envRect, xRadius: size * 0.08, yRadius: size * 0.08)
        env.lineWidth = stroke
        env.stroke()

        let flap = NSBezierPath()
        flap.lineWidth = max(1, size * 0.072)
        flap.lineCapStyle = .round
        flap.lineJoinStyle = .round
        flap.move(to: NSPoint(x: envRect.minX + size * 0.03, y: envRect.maxY - size * 0.03))
        flap.line(to: NSPoint(x: envRect.midX + size * 0.02, y: envRect.midY - size * 0.02))
        flap.line(to: NSPoint(x: envRect.maxX - size * 0.03, y: envRect.maxY - size * 0.03))
        flap.stroke()

        // Solid square 'O' badge on the bottom-left with a crisp circular 'O' punched out via even-odd fill.
        let badgeSize = size * 0.52
        let badgeRect = NSRect(x: size * 0.01, y: size * 0.16, width: badgeSize, height: badgeSize)
        let badge = NSBezierPath(roundedRect: badgeRect, xRadius: size * 0.09, yRadius: size * 0.09)
        let outerO = badgeRect.insetBy(dx: badgeSize * 0.20, dy: badgeSize * 0.19)
        let innerO = outerO.insetBy(dx: badgeSize * 0.17, dy: badgeSize * 0.17)
        badge.appendOval(in: outerO)
        badge.appendOval(in: innerO)
        badge.windingRule = .evenOdd
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            NSBezierPath(
                roundedRect: badgeRect.insetBy(dx: -size * 0.04, dy: -size * 0.04),
                xRadius: size * 0.11, yRadius: size * 0.11
            ).fill()
            ctx.restoreGState()
        }
        badge.fill()
    }

    /// Cached normalized visible-ink bounding box (0...1 of symbol size) so SF Symbols' built-in
    /// transparent padding is trimmed consistently across macOS 12–15+ without re-measuring on every draw.
    private static let sfInkBoundsCache = Locked<[String: CGRect]>([:])

    private static func normalizedInkBounds(for symbolName: String, weight: NSFont.Weight) -> CGRect {
        let key = "\(symbolName):\(weight.rawValue)"
        if let cached = sfInkBoundsCache.withLock({ $0[key] }) { return cached }
        guard let sample = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 32, weight: weight))
        else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        let pxW = max(1, Int(ceil(sample.size.width * 2)))
        let pxH = max(1, Int(ceil(sample.size.height * 2)))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pxW, pixelsHigh: pxH,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        rep.size = sample.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        sample.draw(in: NSRect(origin: .zero, size: sample.size))
        NSGraphicsContext.restoreGraphicsState()

        var minX = pxW, maxX = -1, minY = pxH, maxY = -1
        for y in 0..<pxH {
            for x in 0..<pxW where (rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.08 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        let normalized: CGRect =
            if maxX >= minX, maxY >= minY {
                CGRect(
                    x: CGFloat(minX) / CGFloat(pxW),
                    y: CGFloat(pxH - 1 - maxY) / CGFloat(pxH),
                    width: CGFloat(maxX - minX + 1) / CGFloat(pxW),
                    height: CGFloat(maxY - minY + 1) / CGFloat(pxH))
            } else {
                CGRect(x: 0, y: 0, width: 1, height: 1)
            }
        sfInkBoundsCache.withLock { $0[key] = normalized }
        return normalized
    }

    /// Draws an SF Symbol scaled uniformly by its tight visible ink bounds to `target` inside `size × size`.
    private static func drawTightSF(_ names: [String], size: CGFloat, target: CGFloat, weight: NSFont.Weight = .regular) {
        var resolvedName: String?
        var base: NSImage?
        for name in names {
            if let found = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
                resolvedName = name
                base = found
                break
            }
        }
        guard let name = resolvedName,
            let symbol = base?.withSymbolConfiguration(.init(pointSize: size * 1.3, weight: weight))
        else { return }
        let norm = normalizedInkBounds(for: name, weight: weight)
        let inkW = symbol.size.width * norm.width
        let inkH = symbol.size.height * norm.height
        let scale = min(target / max(inkW, 1), target / max(inkH, 1))
        let drawW = symbol.size.width * scale
        let drawH = symbol.size.height * scale
        let originX = (size - inkW * scale) / 2 - symbol.size.width * norm.minX * scale
        let originY = (size - inkH * scale) / 2 - symbol.size.height * norm.minY * scale
        symbol.draw(in: NSRect(x: originX, y: originY, width: drawW, height: drawH))
    }

    /// iCloud's Apple logo mark, trimmed of SF Symbols' transparent padding so its optical size matches
    /// Gmail and Fastmail across macOS 12 Monterey (`applelogo`) through macOS 15+ (`apple.logo`).
    private static func drawICloud(_ size: CGFloat) {
        drawTightSF(["apple.logo", "applelogo"], size: size, target: size * 0.98)
    }

    /// Yandex's international brand mark: a solid circle with a crisp 'Y' cutout (13 pt, matching Fastmail).
    private static func drawYandex(_ size: CGFloat) {
        NSColor.black.set()
        NSBezierPath(ovalIn: NSRect(x: 0, y: 0, width: size, height: size)).fill()
        if let ctx = NSGraphicsContext.current?.cgContext {
            ctx.saveGState()
            ctx.setBlendMode(.clear)
            let yPath = NSBezierPath()
            yPath.lineWidth = size * 0.145
            yPath.lineCapStyle = .round
            yPath.lineJoinStyle = .round
            let cx = size * 0.50
            let forkY = size * 0.47
            yPath.move(to: NSPoint(x: size * 0.28, y: size * 0.77))
            yPath.line(to: NSPoint(x: cx, y: forkY))
            yPath.line(to: NSPoint(x: size * 0.72, y: size * 0.77))
            yPath.move(to: NSPoint(x: cx, y: forkY))
            yPath.line(to: NSPoint(x: cx, y: size * 0.20))
            yPath.stroke()
            ctx.restoreGState()
        }
    }

    /// SF's network globe, trimmed of transparent padding to match Fastmail's 13 pt ring without clipping.
    private static func drawNetwork(_ size: CGFloat) {
        drawTightSF(["network"], size: size, target: size * 0.96)
    }

    private static let symbolsCache = Locked<[String: String]?>(nil)

    static func invalidateCache() { symbolsCache.withLock { $0 = nil } }

    private static func storedSymbols() -> [String: String] {
        symbolsCache.withLock { cached in
            if let cached { return cached }
            let loaded = (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
            cached = loaded
            return loaded
        }
    }

    /// The symbol chosen for a mailbox, or nil for its default.
    static func symbol(for key: String) -> String? {
        storedSymbols()[key]
    }

    /// nil goes back to the mailbox's default symbol.
    static func set(_ symbol: String?, for key: String) {
        var all = storedSymbols()
        all[key] = symbol
        UserDefaults.standard.set(all, forKey: defaultsKey)
        symbolsCache.withLock { $0 = all }
        NotificationCenter.default.post(name: MailboxColors.didChange, object: nil, userInfo: [MailboxColors.listAffectedKey: false])
    }

    /// Every SF Symbol name this system has, A to Z, as MailMate's Symbols panel lists them.
    static let allNames: [String] = {
        let url = URL(fileURLWithPath: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist")
        guard let data = try? Data(contentsOf: url),
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            let symbols = plist["symbols"] as? [String: Any]
        else { return presets.map(\.symbol).sorted() }
        return symbols.keys.sorted()
    }()
}

import Foundation

/// URL patterns for remote content. Each is valid both as a WebKit content-rule `url-filter`
/// (a limited regex dialect: no `|`, no groups) and as an `NSRegularExpression`, so the counts
/// shown to the user and the rules that do the blocking come from one list.
public enum RemoteContentRules {
    /// Everything that would reach the network.
    public static let remotePatterns = ["^https?:", "^wss?:", "^ftp:"]

    /// Never loaded, even when the user loads remote content: insecure transports and known
    /// open-tracking endpoints. Best effort; 1×1 and hidden images are caught in the HTML instead.
    public static let strictPatterns = [
        "^http:", "^wss?:", "^ftp:",
        "/track/open",  // Mailchimp
        "/wf/open",  // SendGrid
        "/__ptq\\.gif",  // HubSpot
        "/open\\.php", "/open\\.aspx",
        "/pixel\\.gif", "/pixel\\.png", "/beacon\\.gif",
        "^https?://[^/]*google-analytics\\.com",
        "^https?://[^/]*doubleclick\\.net",
        "^https?://[^/]*mixpanel\\.com/track",
        "^https?://[^/]*mailtrack\\.io",
        "^https?://[^/]*mailfoogae\\.appspot\\.com",  // Streak
        "^https?://[^/]*bananatag\\.com",
        "^https?://[^/]*yesware\\.com",
        "^https?://[^/]*getnotify\\.com",
        "^https?://[^/]*mailsuite\\.com",
    ]

    /// A WebKit content-rule list blocking every URL that matches one of `patterns`.
    public static func contentRuleListJSON(_ patterns: [String]) -> String {
        let rules = patterns.map { pattern -> [String: Any] in
            ["trigger": ["url-filter": pattern, "url-filter-is-case-sensitive": false], "action": ["type": "block"]]
        }
        let data = try! JSONSerialization.data(withJSONObject: rules, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private static let strictRegexes = strictPatterns.map { try! NSRegularExpression(pattern: $0, options: .caseInsensitive) }

    public static func isStrict(_ url: String) -> Bool {
        let range = NSRange(url.startIndex..., in: url)
        return strictRegexes.contains { $0.firstMatch(in: url, range: range) != nil }
    }
}

/// A remote resource a message refers to, as the remote-content bar's details list it (MailMate's).
public struct RemoteResource: Sendable, Equatable {
    public var url: String
    /// What refers to it, as MailMate names it: "img src", "td background", "stylesheet", ...
    public var kind: String
    /// Why it's never loaded, if it isn't.
    public var strictType: StrictType?

    public enum StrictType: String, Sendable, CaseIterable {
        case knownTracker = "Known tracker"
        case trackingPixel = "Tracking pixel"
        case insecure = "Insecure connection"
    }

    public init(url: String, kind: String, strictType: StrictType? = nil) {
        self.url = url
        self.kind = kind
        self.strictType = strictType
    }
}

/// HTML ready to display, plus what was found in it.
public struct PreparedHTML: Sendable, Equatable {
    public var html: String
    /// The remote resources referenced (images, stylesheets, fonts, ...), each once, in the page's order.
    public var resources: [RemoteResource]
    public var remoteCount: Int { resources.count }
    /// How many are never loaded.
    public var strictCount: Int { resources.filter { $0.strictType != nil }.count }
}

public enum MessageHTML {
    /// Embedded parts are served as `mmj-cid://<messageId>/<content-id>`.
    public static let cidScheme = "mmj-cid"

    /// - Parameter blockRemote: whether remote images will be blocked. Blocked images are replaced by
    ///   a crossed placeholder box at their declared size; strictly blocked ones always are.
    public static func prepare(_ html: String, messageId: Int64, blockRemote: Bool = true) -> PreparedHTML {
        let withCIDs = rewriteCIDs(pinGenericSansSerif(html), messageId: messageId)
        var pixels = Set<String>()
        let output = replaceRemoteImages(withCIDs, blockRemote: blockRemote, pixels: &pixels)
        let resources = remoteResources(in: withCIDs).map { url, kind in
            RemoteResource(url: url, kind: kind, strictType: strictType(url, pixel: pixels.contains(url)))
        }
        return PreparedHTML(html: output, resources: resources)
    }

    /// A yellow outlined box with an X (as MailMate draws blocked images), with the image's alt text
    /// in the corner. The SVG has no viewBox, so the box fills whatever size the `<img>` has while
    /// the text keeps its normal size.
    public static func blockedImagePlaceholder(alt: String) -> String {
        let text = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = text.isEmpty ? "" : """
            <text x="4" y="13" font-family="Helvetica, Arial, sans-serif" font-size="11" fill="#5C4B00" \
            stroke="#FFFFFF" stroke-width="3" stroke-linejoin="round" paint-order="stroke">\(xmlEscape(text))</text>
            """
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="100%" height="100%">\
            <g fill="none" stroke="#F5C400"><rect x="0" y="0" width="100%" height="100%" stroke-width="2"/>\
            <line x1="0" y1="0" x2="100%" y2="100%" stroke-width="1.5"/>\
            <line x1="100%" y1="0" x2="0" y2="100%" stroke-width="1.5"/></g>\(label)</svg>
            """
        return "data:image/svg+xml;base64," + Data(svg.utf8).base64EncodedString()
    }

    /// The size given to a blocked image that doesn't declare one: room for its alt text, or 40×40.
    static func placeholderSize(alt: String) -> (width: Int, height: Int) {
        let text = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return (40, 40) }
        return (min(300, max(40, Int(Double(text.count) * 6.5) + 10)), 20)
    }

    static func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    /// Decodes the few entities common in attribute values.
    static func htmlUnescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&amp;", with: "&")
    }

    // MARK: Fonts

    private static let sansSerifRegex = try! NSRegularExpression(pattern: #"(?i)(?<![\w-])sans-serif(?![\w-])"#)
    private static let styleBlockRegex = try! NSRegularExpression(pattern: #"(?is)(<style\b[^>]*>)(.*?)(</style>)"#)
    private static let styleOrFaceAttrRegex = try! NSRegularExpression(pattern: #"(?i)(\s(?:style|face)\s*=\s*)("[^"]*"|'[^']*')"#)
    private static let cidRegex = try! NSRegularExpression(pattern: #"(?i)\bcid:([^"'\s)>]+)"#)
    private static let cidAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#")
        return allowed
    }()

    /// Puts `Helvetica` in front of the generic `sans-serif` in CSS (style attributes, `<style>` blocks,
    /// `<font face>`). In WebKit inside an app, bold `sans-serif` falls back to a synthesized bold that
    /// looks heavy; the message page maps `Helvetica` to its real faces, so this keeps bold text crisp.
    static func pinGenericSansSerif(_ html: String) -> String {
        func pin(_ css: String) -> String {
            replace(sansSerifRegex, in: css) { _ in "Helvetica, sans-serif" }
        }
        var out = replace(styleBlockRegex, in: html) { m in m[1] + pin(m[2]) + m[3] }
        out = replace(styleOrFaceAttrRegex, in: out) { m in m[1] + pin(m[2]) }
        return out
    }

    // MARK: Embedded images

    static func rewriteCIDs(_ html: String, messageId: Int64) -> String {
        replace(cidRegex, in: html) { match in
            let cid = match[1].removingPercentEncoding ?? match[1]
            return "\(cidScheme)://\(messageId)/" + (cid.addingPercentEncoding(withAllowedCharacters: cidAllowed) ?? cid)
        }
    }

    // MARK: Remote resources

    private static let remoteURLPattern = #"(?:https?|ftp|wss?):[^"'\s>)]+"#
    private static let remoteAttrRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(src|background|poster|data)\s*=\s*["']?\s*("# + remoteURLPattern + ")")
    private static let stylesheetRegexes = [
        #"(?i)<link\b[^>]*\bhref\s*=\s*["']?\s*("# + remoteURLPattern + ")",
        #"(?i)url\(\s*["']?\s*("# + remoteURLPattern + ")",
        #"(?i)@import\s+["']("# + remoteURLPattern + ")",
    ].map { try! NSRegularExpression(pattern: $0) }
    private static let srcsetRegex = try! NSRegularExpression(pattern: #"(?i)\bsrcset\s*=\s*["']([^"']*)["']"#)

    /// The remote resources the HTML refers to, each once, in its order, with what refers to them as
    /// MailMate names it: "<tag> <attribute>" ("img src", "td background"), "img srcset", or
    /// "stylesheet" (a `<link>`, `@import`, or CSS `url()`, a stylesheet's fonts and images too).
    static func remoteResources(in html: String) -> [(url: String, kind: String)] {
        var found: [(at: Int, url: String, kind: String)] = []
        // An attribute's tag: the name after the nearest "<" before it.
        let text = html as NSString
        func tag(before location: Int) -> String {
            let open = text.range(of: "<", options: .backwards, range: NSRange(location: 0, length: location))
            guard open.location != NSNotFound else { return "element" }
            let rest = text.substring(with: NSRange(location: open.location + 1, length: min(40, location - open.location - 1)))
            let name = rest.prefix { $0.isLetter || $0.isNumber || $0 == "-" }
            return name.isEmpty ? "element" : name.lowercased()
        }
        for (at, groups) in located(remoteAttrRegex, in: html, ns: text) {
            found.append((at, groups[2], "\(tag(before: at)) \(groups[1].lowercased())"))
        }
        for regex in stylesheetRegexes {
            for (at, groups) in located(regex, in: html, ns: text) { found.append((at, groups[1], "stylesheet")) }
        }
        for (at, groups) in located(srcsetRegex, in: html, ns: text) {
            for candidate in groups[1].split(separator: ",") {
                if let url = candidate.split(whereSeparator: \.isWhitespace).first, url.contains("://") {
                    found.append((at, String(url), "img srcset"))
                }
            }
        }
        var seen = Set<String>()
        return found.sorted { $0.at < $1.at }.filter { seen.insert($0.url).inserted }.map { ($0.url, $0.kind) }
    }

    /// Why a resource is never loaded, if it isn't: a known tracker's address, an insecure connection,
    /// or (failing those) a hidden or 1 px image.
    static func strictType(_ url: String, pixel: Bool) -> RemoteResource.StrictType? {
        if RemoteContentRules.isStrict(url) {
            let insecure = ["http:", "ws:", "wss:", "ftp:"].contains { url.lowercased().hasPrefix($0) }
            return insecure ? .insecure : .knownTracker
        }
        return pixel ? .trackingPixel : nil
    }

    private static let imgTagRegex = try! NSRegularExpression(pattern: #"(?i)<img\b[^>]*>"#)
    private static let imgSrcRegex = try! NSRegularExpression(pattern: #"(?i)\bsrc\s*=\s*["']?\s*((?:https?|ftp):[^"'\s>]+)"#)
    private static let imgAltRegex = try! NSRegularExpression(pattern: #"(?i)\balt\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let imgSrcsetAttrRegex = try! NSRegularExpression(pattern: #"(?i)\s+srcset\s*=\s*("[^"]*"|'[^']*'|[^\s>]+)"#)
    private static let styleAttrRegex = try! NSRegularExpression(pattern: #"(?i)\bstyle\s*=\s*["']([^"']*)["']"#)
    private static let widthAttrRegex = try! NSRegularExpression(pattern: #"(?i)\swidth\s*="#)
    private static let widthCSSRegex = try! NSRegularExpression(pattern: #"(?i)(^|[;\s])width\s*:"#)
    private static let heightAttrRegex = try! NSRegularExpression(pattern: #"(?i)\sheight\s*="#)
    private static let heightCSSRegex = try! NSRegularExpression(pattern: #"(?i)(^|[;\s])height\s*:"#)
    private static let tinyWidthAttrRegex = try! NSRegularExpression(pattern: #"(?i)\bwidth\s*=\s*["']?\s*[01](?:px)?\s*(?:["'\s/>])"#)
    private static let tinyHeightAttrRegex = try! NSRegularExpression(pattern: #"(?i)\bheight\s*=\s*["']?\s*[01](?:px)?\s*(?:["'\s/>])"#)
    private static let hiddenStyleRegex = try! NSRegularExpression(pattern: #"(?i)display\s*:\s*none|visibility\s*:\s*hidden"#)
    private static let tinyWidthCSSRegex = try! NSRegularExpression(pattern: #"(?i)\bwidth\s*:\s*[01]px"#)
    private static let tinyHeightCSSRegex = try! NSRegularExpression(pattern: #"(?i)\bheight\s*:\s*[01]px"#)

    /// Rewrites remote `<img>` sources. Hidden or 0–1 px images (classic open-tracking pixels) get an
    /// empty image and are recorded in `pixels`. Other remote images get the placeholder box when
    /// blocked (always, if strictly blocked), with the original URL as a tooltip.
    static func replaceRemoteImages(_ html: String, blockRemote: Bool, pixels: inout Set<String>) -> String {
        var found = Set<String>()
        let result = replace(imgTagRegex, in: html) { match in
            var tag = match[0]
            guard let src = firstGroup(imgSrcRegex, in: tag) else {
                return tag
            }
            if isTrackingPixel(tag) {
                found.insert(src)
                return tag.replacingOccurrences(of: src, with: "data:,")
            }
            guard blockRemote || RemoteContentRules.isStrict(src) else { return tag }
            let alt = htmlUnescape(firstGroups(imgAltRegex, in: tag).map { $0[1] + $0[2] + $0[3] } ?? "")
            tag = replace(imgSrcsetAttrRegex, in: tag) { _ in "" }
            tag = tag.replacingOccurrences(of: src, with: blockedImagePlaceholder(alt: alt))
            var extra = "data-mmj-blocked title=\"Blocked: \(src.replacingOccurrences(of: "\"", with: "&quot;"))\""
            let style = firstGroup(styleAttrRegex, in: tag) ?? ""
            let size = placeholderSize(alt: alt)
            if !hasMatch(widthAttrRegex, in: tag) && !hasMatch(widthCSSRegex, in: style) {
                extra += " width=\"\(size.width)\""
            }
            if !hasMatch(heightAttrRegex, in: tag) && !hasMatch(heightCSSRegex, in: style) {
                extra += " height=\"\(size.height)\""
            }
            return "<img \(extra)" + tag.dropFirst(4)
        }
        pixels.formUnion(found)
        return result
    }

    static func isTrackingPixel(_ tag: String) -> Bool {
        if hasMatch(tinyWidthAttrRegex, in: tag) && hasMatch(tinyHeightAttrRegex, in: tag) {
            return true
        }
        if let style = firstGroup(styleAttrRegex, in: tag) {
            if hasMatch(hiddenStyleRegex, in: style) { return true }
            if hasMatch(tinyWidthCSSRegex, in: style) && hasMatch(tinyHeightCSSRegex, in: style) {
                return true
            }
        }
        return false
    }

    /// Returns which lowercased Content-IDs from `wanted` appear as `cid:<id>` (case-insensitive) in `html`,
    /// scanning UTF-8 bytes in a single pass without copying or lowercasing `html`.
    public static func referencedContentIDs(in html: String, among wanted: Set<String>) -> Set<String> {
        guard !wanted.isEmpty, html.utf8.count >= 4 else { return [] }
        let candidates: [(id: String, bytes: [UInt8], isASCII: Bool)] = wanted.map { id in
            let lower = id.lowercased()
            let bytes = Array(lower.utf8)
            return (lower, bytes, bytes.allSatisfy { $0 < 0x80 })
        }
        func scan(_ buf: UnsafeBufferPointer<UInt8>) -> Set<String> {
            let count = buf.count
            guard count >= 4 else { return [] }
            var remaining = candidates
            var found = Set<String>()
            var i = 0
            let limit = count - 4
            while i <= limit {
                if (buf[i] | 0x20) == 0x63 && (buf[i + 1] | 0x20) == 0x69
                    && (buf[i + 2] | 0x20) == 0x64 && buf[i + 3] == 0x3A
                {
                    let start = i + 4
                    var j = remaining.count - 1
                    while j >= 0 {
                        let cand = remaining[j]
                        let len = cand.bytes.count
                        if start + len <= count {
                            let matched: Bool
                            if cand.isASCII {
                                var ok = true
                                for k in 0..<len {
                                    let b = buf[start + k]
                                    let lowerB = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                                    if lowerB != cand.bytes[k] {
                                        ok = false
                                        break
                                    }
                                }
                                matched = ok
                            } else {
                                let slice = UnsafeBufferPointer(rebasing: buf[start..<(start + len)])
                                matched = String(decoding: slice, as: UTF8.self).lowercased() == cand.id
                            }
                            if matched {
                                found.insert(cand.id)
                                remaining.remove(at: j)
                            }
                        }
                        j -= 1
                    }
                    if remaining.isEmpty { return found }
                    i += 4
                } else {
                    i += 1
                }
            }
            return found
        }
        var mutable = html
        return mutable.withUTF8(scan)
    }

    // MARK: Regex helpers

    private static func hasMatch(_ regex: NSRegularExpression, in text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func firstGroup(_ regex: NSRegularExpression, in text: String) -> String? {
        guard let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), m.numberOfRanges > 1,
            let r = Range(m.range(at: 1), in: text)
        else { return nil }
        return String(text[r])
    }

    private static func firstGroups(_ regex: NSRegularExpression, in text: String) -> [String]? {
        guard let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: text).map { String(text[$0]) } ?? "" }
    }

    /// Each match's location (UTF-16 offset) and groups.
    private static func located(_ regex: NSRegularExpression, in text: String, ns: NSString) -> [(Int, [String])] {
        regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { m in
            (m.range.location, (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: text).map { String(text[$0]) } ?? "" })
        }
    }

    private static func replace(_ regex: NSRegularExpression, in text: String, with transform: ([String]) -> String) -> String {
        let all = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !all.isEmpty else { return text }
        var result = ""
        result.reserveCapacity(text.utf8.count)
        var last = text.startIndex
        for m in all {
            guard let range = Range(m.range, in: text) else { continue }
            let groups = (0..<m.numberOfRanges).map { i in Range(m.range(at: i), in: text).map { String(text[$0]) } ?? "" }
            result += text[last..<range.lowerBound] + transform(groups)
            last = range.upperBound
        }
        return result + text[last...]
    }
}

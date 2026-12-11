import Foundation

/// A message's text split as MailMate's Unquoted Text and Quoted Text conditions see it: what the
/// sender wrote, and what their reply quotes ("> " lines in plain text, blockquotes in HTML). The
/// attribution line before a quote ("On …, … wrote:") is the sender's own text.
public enum QuotedText {
    public struct Split: Equatable, Sendable {
        /// The whole text, as plain text.
        public var all: String
        public var unquoted: String
        public var quoted: String
    }

    /// The plain text when there is one (its "> " lines are reliable), else the HTML's.
    public static func split(text: String?, html: String?) -> Split {
        if let text, !text.isEmpty { return split(plain: text) }
        if let html { return split(html: html) }
        return Split(all: "", unquoted: "", quoted: "")
    }

    public static func split(plain text: String) -> Split {
        var unquoted: [Substring] = [], quoted: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.drop(while: { $0 == " " }).hasPrefix(">") {
                quoted.append(line.drop { $0 == " " || $0 == ">" })
            } else {
                unquoted.append(line)
            }
        }
        return Split(all: text, unquoted: unquoted.joined(separator: "\n"), quoted: quoted.joined(separator: "\n"))
    }

    private static let blockquoteRegex = try! NSRegularExpression(pattern: #"</?blockquote\b[^>]*>"#, options: .caseInsensitive)

    /// Blockquotes (nested ones within the outermost) are the quote; the rest is the sender's.
    public static func split(html: String) -> Split {
        let ns = html as NSString
        let tags = blockquoteRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
        guard !tags.isEmpty else {
            let plain = HTMLText.plainText(html)
            return Split(all: plain, unquoted: plain, quoted: "")
        }
        var unquoted = "", quoted = ""
        var depth = 0
        var at = 0
        for match in tags {
            let range = match.range
            if range.location > at {
                let before = ns.substring(with: NSRange(location: at, length: range.location - at))
                if depth == 0 { unquoted += before } else { quoted += before }
            }
            let closing = range.length >= 2 && ns.character(at: range.location + 1) == UInt16(UInt8(ascii: "/"))
            if closing { depth = max(0, depth - 1) } else { depth += 1 }
            if depth > 0 { quoted += " " } else { unquoted += " " }
            at = NSMaxRange(range)
        }
        if at < ns.length {
            let tail = ns.substring(from: at)
            if depth == 0 { unquoted += tail } else { quoted += tail }
        }
        let unquotedText = HTMLText.plainText(unquoted)
        let quotedText = HTMLText.plainText(quoted)
        let all = unquotedText.isEmpty ? quotedText : quotedText.isEmpty ? unquotedText : unquotedText + "\n" + quotedText
        return Split(all: all, unquoted: unquotedText, quoted: quotedText)
    }
}

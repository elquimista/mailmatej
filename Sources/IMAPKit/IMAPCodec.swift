import Foundation

/// One value of an IMAP response: an atom (NIL included), a string (quoted or literal), or a list.
public indirect enum IMAPValue: Sendable, Equatable {
    case atom(String)
    case string(Data)
    case list([IMAPValue])

    public var atom: String? {
        if case .atom(let text) = self { return text }
        return nil
    }

    /// An atom or string as text (NIL is nil).
    public var text: String? {
        switch self {
        case .atom(let text): text.uppercased() == "NIL" ? nil : text
        case .string(let data): String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        case .list: nil
        }
    }

    public var data: Data? {
        switch self {
        case .string(let data): data
        case .atom(let text): text.uppercased() == "NIL" ? nil : Data(text.utf8)
        case .list: nil
        }
    }
}

/// Reads IMAP responses: a response is a line, continued after each literal ({n} then n bytes).
public struct IMAPResponseParser {
    public enum Segment: Sendable {
        case text([UInt8])
        case literal(Data)
    }

    /// Parses one whole response into its values.
    public static func parse(_ segments: [Segment]) -> [IMAPValue] {
        var parser = Cursor(segments: segments)
        var values: [IMAPValue] = []
        while let value = parser.next() { values.append(value) }
        return values
    }

    private struct Cursor {
        let segments: [Segment]
        var segment = 0
        var offset = 0

        init(segments: [Segment]) { self.segments = segments }

        private var current: [UInt8]? {
            guard segment < segments.count, case .text(let bytes) = segments[segment] else { return nil }
            return bytes
        }

        private mutating func skipSpaces() {
            while let bytes = current, offset < bytes.count, bytes[offset] == 0x20 { offset += 1 }
        }

        /// The next value, or nil at a list's end (or the response's).
        mutating func next(inList: Bool = false) -> IMAPValue? {
            skipSpaces()
            guard let bytes = current else { return nil }
            guard offset < bytes.count else { return nil }
            let byte = bytes[offset]
            switch byte {
            case UInt8(ascii: "("):
                offset += 1
                var items: [IMAPValue] = []
                while true {
                    skipSpaces()
                    guard let now = current, offset < now.count else { break }
                    if now[offset] == UInt8(ascii: ")") {
                        offset += 1
                        break
                    }
                    guard let item = next(inList: true) else { break }
                    items.append(item)
                }
                return .list(items)
            case UInt8(ascii: ")") where inList:
                return nil
            case UInt8(ascii: "\""):
                offset += 1
                var text: [UInt8] = []
                while offset < bytes.count, bytes[offset] != UInt8(ascii: "\"") {
                    if bytes[offset] == UInt8(ascii: "\\"), offset + 1 < bytes.count { offset += 1 }
                    text.append(bytes[offset])
                    offset += 1
                }
                if offset < bytes.count { offset += 1 }
                return .string(Data(text))
            case UInt8(ascii: "{"):
                // A literal: "{n}" ends this text; the data is the next segment.
                segment += 1
                offset = 0
                guard segment < segments.count, case .literal(let data) = segments[segment] else { return .string(Data()) }
                segment += 1
                return .string(data)
            default:
                // An atom, brackets and all ("BODY[]", "BODY[HEADER.FIELDS (FROM TO)]", "[ALERT]"),
                // up to a space or parenthesis outside brackets.
                var text: [UInt8] = []
                var depth = 0
                while offset < bytes.count {
                    let c = bytes[offset]
                    if c == UInt8(ascii: "[") { depth += 1 }
                    if c == UInt8(ascii: "]") { depth -= 1 }
                    if depth <= 0, c == 0x20 || c == UInt8(ascii: "(") || c == UInt8(ascii: ")") { break }
                    text.append(c)
                    offset += 1
                }
                return .atom(String(decoding: text, as: UTF8.self))
            }
        }
    }
}

/// Shared IMAP encoding, decoding, and response parsing helpers.
public enum IMAPCodec {
    /// A FETCH response's items by uppercased name ("UID" → 42, "BODY[]" → the message).
    public static func fetchFields(_ response: [IMAPValue]) -> [String: IMAPValue]? {
        guard response.count >= 3, response[1].atom?.uppercased() == "FETCH", case .list(let items) = response[2] else {
            return nil
        }
        var fields: [String: IMAPValue] = [:]
        var index = 0
        while index + 1 < items.count {
            if let key = items[index].atom?.uppercased() { fields[key] = items[index + 1] }
            index += 2
        }
        return fields
    }

    /// "1:5,9,12:20" for UIDs (sorted, runs as ranges).
    public static func uidSet(_ uids: [UInt32]) -> String {
        let sorted = Array(Set(uids)).sorted()
        guard !sorted.isEmpty else { return "" }
        var parts: [String] = []
        var start = sorted[0], end = sorted[0]
        for uid in sorted.dropFirst() {
            if uid == end + 1 {
                end = uid
            } else {
                parts.append(start == end ? "\(start)" : "\(start):\(end)")
                start = uid
                end = uid
            }
        }
        parts.append(start == end ? "\(start)" : "\(start):\(end)")
        return parts.joined(separator: ",")
    }

    /// Expands an IMAP UID sequence set ("1:3,5,9:10") into individual UIDs in wire order.
    /// Used for RFC 4315 COPYUID mapping where source and destination sets correspond positionally.
    public static func expandUIDSet(_ set: String) -> [UInt32] {
        var result: [UInt32] = []
        for piece in set.split(separator: ",") {
            if let colon = piece.firstIndex(of: ":") {
                guard let a = UInt32(piece[..<colon]), let b = UInt32(piece[piece.index(after: colon)...]) else { continue }
                if a <= b {
                    result.append(contentsOf: a...b)
                } else {
                    result.append(contentsOf: (b...a).reversed())
                }
            } else if let uid = UInt32(piece) {
                result.append(uid)
            }
        }
        return result
    }

    public static func quoted(_ text: String) -> String {
        "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// Parses response codes in brackets from untagged and tagged responses:
    /// e.g. `OK [UIDVALIDITY 3]`, `OK [UIDNEXT 12]`, `OK [HIGHESTMODSEQ 9]`, `OK [COPYUID 3 1:2 10:11]`.
    public static func responseCodes(in responses: [[IMAPValue]]) -> [[String]] {
        var codes: [[String]] = []
        for response in responses {
            for value in response {
                guard let atom = value.atom, atom.hasPrefix("["), atom.hasSuffix("]") else { continue }
                let inner = atom.dropFirst().dropLast()
                let parts = inner.split(separator: " ").map(String.init)
                if !parts.isEmpty { codes.append(parts) }
            }
        }
        return codes
    }

    /// Parses CAPABILITY tokens from untagged `* CAPABILITY ...` or `[CAPABILITY ...]` response codes.
    public static func capabilities(in responses: [[IMAPValue]]) -> Set<String> {
        var caps = Set<String>()
        for response in responses {
            if response.first?.atom?.uppercased() == "CAPABILITY" {
                for value in response.dropFirst() {
                    if let atom = value.atom { caps.insert(atom.uppercased()) }
                }
            }
            for code in responseCodes(in: [response]) where code.first?.uppercased() == "CAPABILITY" {
                for token in code.dropFirst() { caps.insert(token.uppercased()) }
            }
        }
        return caps
    }

    /// The UIDs in SEARCH responses ("SEARCH 4 9 12 (MODSEQ 917)": CONDSTORE's list is skipped).
    public static func searchResults(_ responses: [[IMAPValue]]) -> [UInt32] {
        responses.flatMap { response -> [UInt32] in
            guard response.first?.atom?.uppercased() == "SEARCH" else { return [] }
            return response.dropFirst().compactMap { $0.atom.flatMap { UInt32($0) } }
        }
    }

    /// Parses `[COPYUID <uidvalidity> <source-uids> <dest-uids>]` from tagged/untagged responses.
    public static func copyUID(in responses: [[IMAPValue]]) -> (uidValidity: UInt32, map: [UInt32: UInt32])? {
        for code in responseCodes(in: responses) where code.first?.uppercased() == "COPYUID" && code.count >= 4 {
            guard let validity = UInt32(code[1]) else { continue }
            let src = expandUIDSet(code[2])
            let dst = expandUIDSet(code[3])
            guard src.count == dst.count else { continue }
            return (validity, Dictionary(uniqueKeysWithValues: zip(src, dst)))
        }
        return nil
    }

    /// Parses `[APPENDUID <uidvalidity> <uid>]` from tagged/untagged responses.
    public static func appendUID(in responses: [[IMAPValue]]) -> (uidValidity: UInt32, uid: UInt32)? {
        for code in responseCodes(in: responses) where code.first?.uppercased() == "APPENDUID" && code.count >= 3 {
            guard let validity = UInt32(code[1]), let uid = UInt32(code[2]) else { continue }
            return (validity, uid)
        }
        return nil
    }

    /// Parses RFC 7162 `VANISHED (EARLIER) <uid-set>` and `VANISHED <uid-set>` untagged responses.
    public static func vanishedUIDs(in responses: [[IMAPValue]]) -> [UInt32] {
        var result: [UInt32] = []
        for response in responses {
            guard response.first?.atom?.uppercased() == "VANISHED" else { continue }
            let rest = response.dropFirst()
            for item in rest {
                if case .atom(let set) = item, !set.isEmpty {
                    result.append(contentsOf: expandUIDSet(set))
                }
            }
        }
        return result
    }

    /// "17-Jul-1996 02:44:25 -0700" (RFC 3501 INTERNALDATE). Thread-safe, allocation-free ASCII parser.
    public static func internalDate(_ text: String) -> Date? {
        var s = Substring(text)
        while let first = s.first, first == " " || first == "\t" { s = s.dropFirst() }
        while let last = s.last, last == " " || last == "\t" { s = s.dropLast() }
        if let parsed = parseFastInternalDate(s) { return parsed }
        return internalDateLock.withLock { internalDateFormatter.date(from: String(s)) }
    }

    /// Formats a Date as RFC 3501 APPEND date-time: `"17-Jul-1996 02:44:25 +0000"`.
    public static func formatInternalDate(_ date: Date) -> String {
        internalDateLock.withLock { utcDateFormatter.string(from: date) }
    }

    private static func parseFastInternalDate(_ s: Substring) -> Date? {
        let bytes = Array(s.utf8)
        let n = bytes.count
        guard n == 25 || n == 26 else { return nil }
        var i = 0
        func digit(_ idx: Int) -> Int? {
            let b = bytes[idx]
            return (b >= 0x30 && b <= 0x39) ? Int(b - 0x30) : nil
        }
        let day: Int
        if n == 26 {
            guard let d0 = digit(0), let d1 = digit(1) else { return nil }
            day = d0 * 10 + d1
            i = 2
        } else {
            guard let d0 = digit(0) else { return nil }
            day = d0
            i = 1
        }
        guard (1...31).contains(day), bytes[i] == 0x2D else { return nil }
        let month: Int
        switch (bytes[i + 1] | 0x20, bytes[i + 2] | 0x20, bytes[i + 3] | 0x20) {
        case (0x6A, 0x61, 0x6E): month = 1
        case (0x66, 0x65, 0x62): month = 2
        case (0x6D, 0x61, 0x72): month = 3
        case (0x61, 0x70, 0x72): month = 4
        case (0x6D, 0x61, 0x79): month = 5
        case (0x6A, 0x75, 0x6E): month = 6
        case (0x6A, 0x75, 0x6C): month = 7
        case (0x61, 0x75, 0x67): month = 8
        case (0x73, 0x65, 0x70): month = 9
        case (0x6F, 0x63, 0x74): month = 10
        case (0x6E, 0x6F, 0x76): month = 11
        case (0x64, 0x65, 0x63): month = 12
        default: return nil
        }
        guard bytes[i + 4] == 0x2D,
            let y0 = digit(i + 5), let y1 = digit(i + 6), let y2 = digit(i + 7), let y3 = digit(i + 8),
            bytes[i + 9] == 0x20,
            let h0 = digit(i + 10), let h1 = digit(i + 11), bytes[i + 12] == 0x3A,
            let m0 = digit(i + 13), let m1 = digit(i + 14), bytes[i + 15] == 0x3A,
            let s0 = digit(i + 16), let s1 = digit(i + 17), bytes[i + 18] == 0x20,
            bytes[i + 19] == 0x2B || bytes[i + 19] == 0x2D,
            let zh0 = digit(i + 20), let zh1 = digit(i + 21), let zm0 = digit(i + 22), let zm1 = digit(i + 23)
        else { return nil }
        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        let hour = h0 * 10 + h1
        let minute = m0 * 10 + m1
        let second = s0 * 10 + s1
        let zHours = zh0 * 10 + zh1
        let zMins = zm0 * 10 + zm1
        guard (0...23).contains(hour), (0...59).contains(minute), (0...60).contains(second), zHours <= 23, zMins <= 59 else {
            return nil
        }
        let maxDay: Int = switch month {
        case 2: (year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)) ? 29 : 28
        case 4, 6, 9, 11: 30
        default: 31
        }
        guard day <= maxDay else { return nil }
        let y = year - (month <= 2 ? 1 : 0)
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = month + (month > 2 ? -3 : 9)
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let days = era * 146_097 + doe - 719_468
        let offset = (zHours * 60 + zMins) * 60 * (bytes[i + 19] == 0x2D ? -1 : 1)
        return Date(timeIntervalSince1970: Double(days) * 86400.0 + Double(hour * 3600 + minute * 60 + second - offset))
    }

    private static let internalDateLock = NSLock()
    private static let internalDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "d-MMM-yyyy HH:mm:ss Z"
        return formatter
    }()
    private static let utcDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
        return formatter
    }()

    /// Decodes IMAP's modified UTF-7 (RFC 3501 §5.1.3): `"&AOk-"` → `"é"`, `"&-"` → `"&"`.
    public static func decodeModifiedUTF7(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var rest = text[...]
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            guard let dash = rest[amp...].firstIndex(of: "-") else { out += rest[amp...]; return out }
            let encoded = rest[rest.index(after: amp)..<dash]
            if encoded.isEmpty {
                out += "&"
            } else {
                var base64 = encoded.replacingOccurrences(of: ",", with: "/")
                while base64.count % 4 != 0 { base64 += "=" }
                if let data = Data(base64Encoded: base64), let decoded = String(data: data, encoding: .utf16BigEndian) {
                    out += decoded
                } else {
                    out += rest[amp...dash]
                }
            }
            rest = rest[rest.index(after: dash)...]
        }
        return out + rest
    }

    /// Encodes a mailbox name to IMAP's modified UTF-7 (RFC 3501 §5.1.3): `"é"` → `"&AOk-"`, `"&"` → `"&-"`.
    public static func encodeModifiedUTF7(_ text: String) -> String {
        var out = ""
        var pending: [UInt16] = []
        func flush() {
            guard !pending.isEmpty else { return }
            var bytes = Data(capacity: pending.count * 2)
            for unit in pending {
                bytes.append(UInt8(unit >> 8))
                bytes.append(UInt8(unit & 0xFF))
            }
            let b64 = bytes.base64EncodedString()
                .replacingOccurrences(of: "/", with: ",")
                .replacingOccurrences(of: "=", with: "")
            out += "&\(b64)-"
            pending.removeAll(keepingCapacity: true)
        }
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v >= 0x20 && v <= 0x7E {
                flush()
                if v == 0x26 {  // '&'
                    out += "&-"
                } else {
                    out.unicodeScalars.append(scalar)
                }
            } else {
                for unit in String(scalar).utf16 { pending.append(unit) }
            }
        }
        flush()
        return out
    }
}

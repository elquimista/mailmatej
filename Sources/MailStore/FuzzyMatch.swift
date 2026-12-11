import Foundation

/// Matches typed letters in order, not necessarily next to each other, as MailMate's mailbox picker does:
/// "postin" finds "postmaster@x.com Inbox". Lower scores are better matches: letters that run together
/// and start words cost least.
public enum FuzzyMatch {
    /// Pre-processed candidate texts so repeated filtering keystrokes avoid lowercasing and
    /// word-boundary computation on every keystroke.
    public struct Prepared: Sendable {
        fileprivate struct Entry: Sendable {
            let ascii: [UInt8]?
            let chars: [Character]
            let startsWord: [Bool]

            init(_ raw: String) {
                let lowered = raw.lowercased()
                if lowered.utf8.allSatisfy({ $0 < 0x80 }) {
                    let bytes = Array(lowered.utf8)
                    var starts = [Bool](repeating: false, count: bytes.count)
                    for i in bytes.indices {
                        if i == 0 {
                            starts[i] = true
                        } else {
                            let p = bytes[i - 1]
                            let isAlphaNum = (p >= 0x61 && p <= 0x7A) || (p >= 0x30 && p <= 0x39)
                            starts[i] = !isAlphaNum
                        }
                    }
                    self.ascii = bytes
                    self.chars = []
                    self.startsWord = starts
                } else {
                    let chars = Array(lowered)
                    var starts = [Bool](repeating: false, count: chars.count)
                    for i in chars.indices {
                        starts[i] = i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber)
                    }
                    self.ascii = nil
                    self.chars = chars
                    self.startsWord = starts
                }
            }
        }

        fileprivate let entries: [Entry]

        public init(_ texts: [String]) {
            self.entries = texts.map(Entry.init)
        }
    }

    /// Pre-split, pre-lowercased query prepared once per keystroke and reused across all candidates.
    public struct Query: Sendable {
        fileprivate struct Word: Sendable {
            let ascii: [UInt8]?
            let chars: [Character]

            init(_ raw: Substring) {
                if raw.utf8.allSatisfy({ $0 < 0x80 }) {
                    self.ascii = Array(raw.utf8)
                    self.chars = []
                } else {
                    self.ascii = nil
                    self.chars = Array(raw)
                }
            }
        }

        fileprivate let words: [Word]
        public var isEmpty: Bool { words.isEmpty }

        public init(_ query: String) {
            let lowered = query.lowercased()
            self.words = lowered.split(separator: " ").map(Word.init)
        }
    }

    /// Reusable DP scratch buffers passed across candidate evaluations to eliminate heap churn.
    public struct Scratch: Sendable {
        fileprivate var best: [Int] = []
        fileprivate var next: [Int] = []

        public init() {}
    }

    /// The best score of `query` (its space-separated words each matched on their own) in any of
    /// `texts`, or nil if some word matches none of them.
    public static func score(_ query: String, in texts: [String]) -> Int? {
        let q = Query(query)
        guard !q.isEmpty else { return 0 }
        let prepared = Prepared(texts)
        var scratch = Scratch()
        return score(q, in: prepared, scratch: &scratch)
    }

    /// Scores a pre-parsed `Query` against a pre-processed `Prepared` candidate using reusable `Scratch` buffers.
    public static func score(_ query: Query, in prepared: Prepared, scratch: inout Scratch) -> Int? {
        guard !query.words.isEmpty else { return 0 }
        var total = 0
        for word in query.words {
            var bestForWord = Int.max
            for entry in prepared.entries {
                if let s = scoreWord(word, in: entry, scratch: &scratch), s < bestForWord {
                    bestForWord = s
                    if s == 0 { break }
                }
            }
            guard bestForWord < Int.max else { return nil }
            total += bestForWord
        }
        return total
    }

    /// The cheapest way to find `word`'s letters in order in `text`: 0 per letter that starts a word or
    /// follows the previous one, 1 for a letter inside a word, 3 for each jump over skipped letters.
    static func score(_ word: String, in text: String) -> Int? {
        var scratch = Scratch()
        return scoreWord(Query.Word(word[...]), in: Prepared.Entry(text), scratch: &scratch)
    }

    private static func scoreWord(_ word: Query.Word, in entry: Prepared.Entry, scratch: inout Scratch) -> Int? {
        if let w = word.ascii, let t = entry.ascii {
            return scoreDP(w, in: t, startsWord: entry.startsWord, scratch: &scratch)
        }
        let w = word.ascii.map { $0.map { Character(UnicodeScalar($0)) } } ?? word.chars
        let t = entry.ascii.map { $0.map { Character(UnicodeScalar($0)) } } ?? entry.chars
        return scoreDP(w, in: t, startsWord: entry.startsWord, scratch: &scratch)
    }

    private static func scoreDP<T: Equatable>(
        _ w: [T], in t: [T], startsWord: [Bool], scratch: inout Scratch
    ) -> Int? {
        let wCount = w.count
        let tCount = t.count
        guard wCount > 0 else { return 0 }
        guard wCount <= tCount else { return nil }

        // Fast linear subsequence pre-check: rejects non-matches in O(N) without touching DP buffers.
        var wi = 0
        for tj in t {
            if tj == w[wi] {
                wi += 1
                if wi == wCount { break }
            }
        }
        guard wi == wCount else { return nil }

        let unreachable = Int.max / 4
        if scratch.best.count < tCount {
            scratch.best = [Int](repeating: unreachable, count: tCount)
            scratch.next = [Int](repeating: unreachable, count: tCount)
        }

        let w0 = w[0]
        for j in 0..<tCount {
            scratch.best[j] = (t[j] == w0) ? (startsWord[j] ? 0 : 1) : unreachable
        }
        for i in 1..<wCount {
            let wiChar = w[i]
            var cheapestBefore = unreachable  // min over k < j - 1 of best[k] (a jump)
            for j in 0..<tCount {
                if j >= 2 {
                    let prev2 = scratch.best[j - 2]
                    if prev2 < cheapestBefore { cheapestBefore = prev2 }
                }
                guard t[j] == wiChar else {
                    scratch.next[j] = unreachable
                    continue
                }
                let adjacent = j >= 1 ? scratch.best[j - 1] : unreachable
                let jump = cheapestBefore == unreachable ? unreachable : cheapestBefore + 3 + (startsWord[j] ? 0 : 1)
                scratch.next[j] = min(adjacent, jump)
            }
            swap(&scratch.best, &scratch.next)
        }
        var result = unreachable
        for j in 0..<tCount {
            let v = scratch.best[j]
            if v < result { result = v }
        }
        return result >= unreachable ? nil : result
    }
}

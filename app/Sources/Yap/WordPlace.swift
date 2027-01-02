import Foundation

/// Where a word sits in the text a caller sent, in UTF-16 units (what a JavaScript
/// string and `NSString` count in). `rough`: the word was rewritten by the cleanup and
/// this is what it was rewritten from.
struct WordPlace: Equatable {
    var from: Int
    var to: Int
    var rough = false
}

/// What the backend says the next stretch of a marked stream is (`mark` in server.py).
struct SegmentMark: Decodable, Equatable {
    var text: String
    var samples: Int
    var silence: Int
    /// [start, end] in seconds for each word of `text`, nil for one that is not sure;
    /// nil for them all when the engine cannot tell.
    var times: [[Double]?]?
}

/// Finds the words that are spoken in the text that was sent. The cleanup before
/// reading drops and rewrites parts of it, so the two are matched up word by word
/// instead of asking every cleanup rule to keep count.
enum WordMap {
    struct Token { var key: String; var from: Int; var to: Int }

    /// Runs of letters and digits, apostrophes included.
    static func tokens(_ text: String) -> [Token] {
        var out: [Token] = [], key = "", from = 0, at = 0
        func end() { if !key.isEmpty { out.append(Token(key: key.lowercased(), from: from, to: at)); key = "" } }
        for c in text {
            let part = c.isLetter || c.isNumber || ((c == "'" || c == "’") && !key.isEmpty)
            if part {
                if key.isEmpty { from = at }
                if c != "'" && c != "’" { key.append(c) }
            } else { end() }
            at += c.utf16.count
        }
        end()
        return out
    }

    /// For every whitespace-separated word of `spoken`, its place in `sent`; nil when
    /// nothing in `sent` stands for it.
    static func places(of spoken: String, in sent: String) -> [WordPlace?] {
        let said = tokens(spoken), given = tokens(sent)
        let pair = align(said.map(\.key), given.map(\.key))
        var place = [WordPlace?](repeating: nil, count: said.count)
        var i = 0
        while i < said.count {
            if let j = pair[i] { place[i] = WordPlace(from: given[j].from, to: given[j].to); i += 1; continue }
            var end = i
            while end < said.count, pair[end] == nil { end += 1 }
            // Rewritten words stand between two that were not: so does what they came from.
            let first = i == 0 ? 0 : pair[i - 1]! + 1
            let last = end < said.count ? pair[end]! : given.count
            let gap = last - first
            if gap == end - i {
                for k in 0..<gap { place[i + k] = WordPlace(from: given[first + k].from, to: given[first + k].to, rough: true) }
            } else if gap > 0 && gap <= 8 {
                for k in i..<end { place[k] = WordPlace(from: given[first].from, to: given[last - 1].to, rough: true) }
            }
            i = end
        }
        var out: [WordPlace?] = [], t = 0
        for word in spoken.split(omittingEmptySubsequences: false, whereSeparator: \.isWhitespace) {
            // Measured, not counted: a separator can be two units (CR LF is one Character
            // of two UTF-16 units), so one unit per separator drifts off the tokens.
            let end = spoken.utf16.distance(from: spoken.startIndex, to: word.endIndex)
            if word.isEmpty { continue }
            var whole: WordPlace?
            while t < said.count, said[t].from < end {
                if let p = place[t] {
                    whole = whole.map { WordPlace(from: min($0.from, p.from), to: max($0.to, p.to), rough: $0.rough || p.rough) } ?? p
                }
                t += 1
            }
            out.append(whole)
        }
        return out
    }

    /// For each of `a`, the index of its match in `b`, in order. Linear while the two
    /// agree; after a difference it looks for the nearest place where they agree again,
    /// and far ahead in `b` for a table or a code block the cleanup dropped.
    static func align(_ a: [String], _ b: [String]) -> [Int?] {
        var out = [Int?](repeating: nil, count: a.count)
        var i = 0, j = 0, lost = 0
        // The further away, the more words have to agree before it counts.
        func agree(_ x: Int, _ y: Int) -> Bool {
            guard x < a.count, y < b.count else { return false }
            let need = min(3, x - i + y - j), n = min(need, a.count - x, b.count - y)
            return (0..<n).allSatisfy { a[x + $0] == b[y + $0] } && (n == need || n == a.count - x)
        }
        search: while i < a.count && j < b.count && lost < 20 {
            if a[i] == b[j] { out[i] = j; i += 1; j += 1; continue }
            for d in 1...40 { for skip in 0...d where agree(i + skip, j + d - skip) { i += skip; j += d - skip; continue search } }
            for far in 41..<max(42, min(5000, b.count - j)) { for skip in 0...4 where agree(i + skip, j + far) { i += skip; j += far; continue search } }
            i += 1
            lost += 1
        }
        return out
    }
}

/// Follows one read: which word of the text that was sent is being heard. Fed by the
/// stream, asked with the player's own position. Kept only while that read plays.
final class ReadTracker: @unchecked Sendable {
    /// `sure`: its time is known. One that is not is never reported: no light is better
    /// than a light on the wrong word.
    private struct Word { var start: Double; var place: WordPlace?; var sure: Bool }
    /// A word the ear missed is still sure when the words around it leave this little room.
    private static let room = 0.6
    /// `words` seconds are counted from the start of the read.
    private struct Segment { var start: Double; var spoken: [String]; var words: [Word] }

    // Everything below belongs to `q`. Work is only ever queued on it, so following
    // the words never holds the audio up.
    private let q = DispatchQueue(label: "com.yap.wordplace", qos: .userInitiated)
    private var cleaned: [String] = []
    private var places: [WordPlace?] = []
    private var cursor = 0
    private var segments: [Segment] = []
    private var end = 0.0
    private var unheard = [Float]()      // audio of the last segment, while its times are wanted
    private var wanted = 0
    private var hearing: Task<Void, Never>?
    private let ear: @Sendable ([Float], [String]) async -> [Double?]?

    /// `ear` places known words in audio when the engine cannot (see `WordEar`).
    init(sent: String, cleaned text: String, ear: @escaping @Sendable ([Float], [String]) async -> [Double?]? = WordEar.starts) {
        self.ear = ear
        q.async {
            self.cleaned = text.split(whereSeparator: \.isWhitespace).map(String.init)
            self.places = WordMap.places(of: text, in: sent)
        }
    }

    func mark(_ m: SegmentMark) {
        q.async {
            let spoken = m.text.split(whereSeparator: \.isWhitespace).map(String.init)
            let seconds = Double(m.samples) / 24000
            let known = m.times?.count == spoken.count ? m.times : nil
            let guess = Self.estimate(spoken, seconds: seconds)
            var latest = 0.0
            let words = spoken.indices.map { i in
                let start = known?[i]?.first
                latest = max(latest, start ?? (known == nil ? guess[i] : latest))
                return Word(start: self.end + latest, place: self.find(spoken[i]), sure: start != nil)
            }
            self.segments.append(Segment(start: self.end, spoken: spoken, words: words))
            self.end += seconds + Double(m.silence) / 24000
            self.unheard = []
            self.wanted = known == nil ? m.samples : 0
        }
    }

    /// The PCM the stream hands to the player, in the same order.
    func audio(_ data: Data) {
        q.async {
            guard self.wanted > 0 else { return }
            data.withUnsafeBytes { raw in
                for i in 0..<min(raw.count / 2, self.wanted - self.unheard.count) {
                    self.unheard.append(Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 2, as: Int16.self))) / 32768)
                }
            }
            guard self.unheard.count >= self.wanted else { return }
            let samples = self.unheard, index = self.segments.count - 1, spoken = self.segments[index].spoken
            self.unheard = []
            self.wanted = 0
            self.hearing = Task { [ear = self.ear] in
                guard let found = await ear(samples, spoken) else { return }
                self.q.async { self.correct(index, found, seconds: Double(samples.count) / 24000) }
            }
        }
    }

    /// The words of the last marked stretch, once their times are as good as they get.
    /// `at` is in seconds into the stretch. Left out: a word that stands for nothing in
    /// the text that was sent, and one whose time is not sure.
    /// It may take seconds, and the next stretch may be marked meanwhile.
    func settled() -> Task<[(place: WordPlace, at: Double)], Never> {
        let (index, hearing) = q.sync { (segments.count - 1, self.hearing) }
        return Task {
            await hearing?.value
            return q.sync {
                guard index >= 0 else { return [] }
                let s = segments[index]
                return s.words.compactMap { w in w.sure ? w.place.map { ($0, w.start - s.start) } : nil }
            }
        }
    }

    /// The word heard at `seconds` into the read. Outer nil: nothing yet. Inner nil: a
    /// word that stands for nothing in the text that was sent, or whose time is not sure.
    func word(at seconds: Double) -> WordPlace?? {
        q.sync {
            guard let s = segments.last(where: { $0.start <= seconds }) ?? segments.first,
                  let w = s.words.last(where: { $0.start <= seconds }) else { return nil }
            return .some(w.sure ? w.place : nil)
        }
    }

    /// Test hook: every word's start so far.
    var starts: [(word: String, start: Double, sure: Bool)] {
        q.sync { segments.flatMap { s in zip(s.spoken, s.words).map { ($0, $1.start, $1.sure) } } }
    }

    private func correct(_ index: Int, _ found: [Double?], seconds: Double) {
        let s = segments[index]
        guard found.count == s.words.count else { return }
        // A word the ear missed is shared out between the neighbours it did find.
        let guess = Self.estimate(s.spoken, seconds: seconds)
        var known: [(Double, Double)] = [(0, 0)]    // (guess, real)
        for (g, f) in zip(guess, found) { if let f, f >= known.last!.1 { known.append((g, f)) } }
        known.append((seconds, seconds))
        for i in s.words.indices {
            let b = known.firstIndex { $0.0 > guess[i] } ?? known.count - 1, a = max(0, b - 1)
            let span = known[b].0 - known[a].0
            let t = span > 0 ? (guess[i] - known[a].0) / span : 0
            segments[index].words[i].start = s.start + known[a].1 + t * (known[b].1 - known[a].1)
            segments[index].words[i].sure = known.contains { $0.0 == guess[i] } || known[b].1 - known[a].1 <= Self.room
        }
    }

    /// The backend speaks the cleaned words in order and drops the pieces that hold
    /// nothing to say. A word it changed has no place: looking far ahead for one like it
    /// would put everything after it in another sentence.
    private func find(_ word: String) -> WordPlace? {
        var skipped = 0, i = cursor
        while i < cleaned.count, skipped < 4 {
            if cleaned[i] == word {
                cursor = i + 1
                return i < places.count ? places[i] : nil
            }
            if cleaned[i].contains(where: { $0.isLetter || $0.isNumber }) { skipped += 1 }
            i += 1
        }
        return nil
    }

    /// Starts shared out by length, a pause counted after punctuation.
    static func estimate(_ words: [String], seconds: Double) -> [Double] {
        let weights = words.map { w -> Double in
            Double(max(1, w.count)) + 1 + (w.last.map { ",;:.!?".contains($0) } == true ? 3 : 0)
        }
        let total = weights.reduce(0, +)
        var at = 0.0
        return weights.map { w in defer { at += w / total * seconds }; return at }
    }
}

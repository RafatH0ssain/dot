import Foundation
import os

/// One correction for words Dot mishears.
///
/// The person types the words Dot hears as plain comma separated text, so
/// `heard` keeps exactly what was typed: editing it in a text field never
/// rewrites it into another shape.
public struct WordReplacement: Codable, Equatable, Sendable {
    /// What Dot writes in place of the words it heard.
    public var write: String
    /// The words Dot hears, separated by commas.
    public var heard: String
    /// What identifies this row while Settings lists it.
    ///
    /// It is made afresh when a row is created or read from the file and is
    /// never encoded, so the file keeps the same shape. Equality compares only
    /// the two fields, because the id is a handle for one live row and two rows
    /// with the same words mean the same correction.
    public let id: UUID

    /// Creates a correction. Both fields start empty, which is the state a row
    /// is in the moment it is added.
    public init(write: String = "", heard: String = "") {
        self.id = UUID()
        self.write = write
        self.heard = heard
    }

    private enum CodingKeys: String, CodingKey {
        case write
        case heard
    }

    /// Reads one correction, keeping every field it can.
    ///
    /// Each field is read on its own: a missing key, or a value of another type
    /// where a string belongs, loads as an empty string instead of failing the
    /// row and the rest of the list with it. A row left empty on both sides is
    /// dropped by ``DotConfig`` at load.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = UUID()
        self.write = (try? container.decodeIfPresent(String.self, forKey: .write)) ?? ""
        self.heard = (try? container.decodeIfPresent(String.self, forKey: .heard)) ?? ""
    }

    /// Two corrections are equal when they hold the same words, whatever id
    /// their live row carries.
    public static func == (lhs: WordReplacement, rhs: WordReplacement) -> Bool {
        lhs.write == rhs.write && lhs.heard == rhs.heard
    }

    /// The words of `text` with every usable row applied to them.
    ///
    /// The whole list becomes one regular expression and the text is walked
    /// once, so the words one row writes are never looked at again: a row that
    /// produces a phrase another row also corrects leaves that phrase alone.
    /// Written text is inserted as it stands, so a `$` or a backslash in
    /// `write` is a plain character rather than part of the pattern. The
    /// compiled expression and ordered phrases are cached for the last list,
    /// so a preview and the delivery that follows it do not compile the
    /// pattern twice.
    ///
    /// Only whole words match. The boundary uses Unicode letters, marks,
    /// numbers, format characters and the underscore, so a correction neither
    /// fires inside a longer word or beside a digit nor inside an emoji joined
    /// by a zero-width joiner. A word after an apostrophe is refused only when
    /// it is the tail of an English contraction: the text before the match is
    /// a letter, mark or number and an apostrophe, and the text from the match
    /// is `s`, `t`, `d`, `m`, `ll`, `re` or `ve` followed by a character that
    /// is not a letter, mark, number, format character or underscore. So `t`
    /// does not change the end of `don't`, while `clock` still changes in
    /// `o'clock`, `all` in `y'all`, `roll` in `rock'n'roll`, `IA` in `l'IA`
    /// and `accord` in `d'accord`. A whole phrase before a possessive still
    /// changes: `anand's` becomes `Anand's`.
    ///
    /// Phrases are normalized to NFC before the pattern is built, so a phrase
    /// typed with a combining accent matches the precomposed letters a service
    /// sends. The text itself is never normalized: its characters, including
    /// combining marks, come out exactly as they went in.
    ///
    /// Case matching follows Unicode simple case folding: a phrase with `i` or
    /// `I` matches both ASCII letters, but not the Turkish dotted capital `İ`
    /// or the dotless `ı`, which stay separate letters.
    ///
    /// - Parameters:
    ///   - replacements: the corrections to apply, in the order they are listed.
    ///   - text: the words Dot heard.
    /// - Returns: the corrected words, or `text` unchanged when no row has
    ///   both something to write and a phrase to hear.
    public static func apply(_ replacements: [WordReplacement], to text: String) -> String {
        guard !replacements.isEmpty else { return text }
        let key = replacements.map { Key(write: $0.write, heard: $0.heard) }
        if let cached = preparedCache.withLock({ $0 }), cached.key == key {
            return corrected(cached, in: text)
        }
        let prepared = prepare(key: key, from: replacements)
        preparedCache.withLock { $0 = prepared }
        return corrected(prepared, in: text)
    }

    /// Sorts the usable phrases and compiles the pattern for one list.
    private static func prepare(
        key: [Key],
        from replacements: [WordReplacement]
    ) -> Prepared {
        var heard: [Phrase] = []
        for (row, replacement) in replacements.enumerated() {
            let write = replacement.write.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !write.isEmpty else { continue }
            for piece in replacement.heard.split(separator: ",", omittingEmptySubsequences: false) {
                let phrase = piece.trimmingCharacters(in: .whitespacesAndNewlines)
                    .precomposedStringWithCanonicalMapping
                guard !phrase.isEmpty else { continue }
                let words = phrase.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                guard !words.isEmpty else { continue }
                heard.append(Phrase(write: write, words: words, phrase: phrase, row: row))
            }
        }
        guard !heard.isEmpty else { return Prepared(key: key, regex: nil, phrases: []) }

        // The longest phrase is tried first, so a longer phrase starting at the
        // same place wins the match. The row number settles a tie, which keeps
        // the earlier row when two rows carry phrases of the same length.
        let ordered = heard.sorted { lhs, rhs in
            if lhs.phrase.count != rhs.phrase.count {
                return lhs.phrase.count > rhs.phrase.count
            }
            return lhs.row < rhs.row
        }

        // One pattern for the whole list: the words the person typed between
        // two words of a phrase stand for any run of whitespace, so a phrase
        // written with a space still matches the newline the service returned.
        // Either apostrophe stands for both: a text field can curl the one that
        // was typed while the service sends the straight one.
        let branches = ordered.map { phrase in
            "("
                + phrase.words
                    .map { word in
                        NSRegularExpression.escapedPattern(for: word)
                            .replacingOccurrences(of: "['’]", with: "['’]", options: .regularExpression)
                    }
                    .joined(separator: "\\s+")
                + ")"
        }
        // A match cannot begin inside a word, number, format sequence or
        // underscore, nor on the s, t, d, m, ll, re or ve that ends an English
        // contraction after a letter and an apostrophe. Any other word after an
        // apostrophe still matches, so `clock` changes in `o'clock`.
        let pattern = "(?<![\\p{L}\\p{M}\\p{N}\\p{Cf}_])"
            + "(?!(?<=[\\p{L}\\p{M}\\p{N}]['’])(?:s|t|d|m|ll|re|ve)(?![\\p{L}\\p{M}\\p{N}\\p{Cf}_]))(?:"
            + branches.joined(separator: "|")
            + ")(?![\\p{L}\\p{M}\\p{N}\\p{Cf}_])"
        let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        return Prepared(key: key, regex: regex, phrases: ordered)
    }

    /// Walks the text once with a prepared list.
    private static func corrected(_ prepared: Prepared, in text: String) -> String {
        guard let regex = prepared.regex else { return text }
        let ordered = prepared.phrases
        var corrected = ""
        var written = text.startIndex
        let whole = NSRange(text.startIndex ..< text.endIndex, in: text)
        for match in regex.matches(in: text, range: whole) {
            guard let range = Range(match.range, in: text) else { continue }
            // Only one branch of the alternation can have matched, so the one
            // capture group holding a range names the row that owns these words.
            guard let group = (1 ... ordered.count).first(where: { match.range(at: $0).location != NSNotFound })
            else { continue }
            corrected += text[written ..< range.lowerBound]
            corrected += ordered[group - 1].write
            written = range.upperBound
        }
        corrected += text[written...]
        return corrected
    }

    /// The last list turned into a pattern.
    ///
    /// A preview and the delivery that follows it ask for the same corrections
    /// while the list has not changed. The key holds the row values in list
    /// order and leaves out the row ids, so new ids still hit while a changed
    /// word or order rebuilds the pattern and phrase order.
    private static let preparedCache = OSAllocatedUnfairLock<Prepared?>(initialState: nil)

    /// The row values that decide the compiled pattern, in list order.
    private struct Key: Equatable, Sendable {
        let write: String
        let heard: String
    }

    /// A compiled list ready to walk a transcript.
    ///
    /// `NSRegularExpression` is immutable and documented safe to use from more
    /// than one thread, so the compiled expression can be shared by callers.
    private struct Prepared: @unchecked Sendable {
        let key: [Key]
        let regex: NSRegularExpression?
        let phrases: [Phrase]
    }

    /// One usable correction, in the shape the pattern is built from.
    private struct Phrase: Sendable {
        /// The trimmed words Dot writes.
        let write: String
        /// The phrase split into words, which is what the pattern joins again
        /// with the whitespace a person may have typed instead.
        let words: [String]
        /// The phrase as it was typed, kept only to compare lengths.
        let phrase: String
        /// The row the phrase came from, which settles a tie between rows.
        let row: Int
    }
}

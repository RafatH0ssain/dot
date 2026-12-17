import XCTest

@testable import DotCore

/// The corrections Dot applies to the words it mishears.
///
/// Every word in this file is invented for the test. Nothing here may name a
/// real product, service or model, because a test is a document people read.
final class WordReplacementTests: XCTestCase {
    private let rows = [WordReplacement(write: "Quillmark", heard: "Zephyrine")]

    func testAListedPhraseIsReplaced() {
        XCTAssertEqual(WordReplacement.apply(rows, to: "Zephyrine spoke"), "Quillmark spoke")
    }

    func testSeveralPhrasesInOneRow() {
        let row = [WordReplacement(write: "Quillmark", heard: "Zephyrine, Thistledown")]
        XCTAssertEqual(
            WordReplacement.apply(row, to: "Zephyrine met Thistledown"),
            "Quillmark met Quillmark"
        )
    }

    func testCapitalsAreIgnored() {
        XCTAssertEqual(WordReplacement.apply(rows, to: "ZEPHYRINE spoke"), "Quillmark spoke")
        XCTAssertEqual(WordReplacement.apply(rows, to: "zephyrine spoke"), "Quillmark spoke")
    }

    /// The written word keeps its own casing even when the person typed the
    /// same word in a different case on both sides of the row.
    func testTheWrittenCasingWinsWhenTheHeardPhraseIsTheSameWord() {
        let row = [WordReplacement(write: "Zephyrine", heard: "zephyrine")]
        XCTAssertEqual(WordReplacement.apply(row, to: "ZEPHYRINE spoke"), "Zephyrine spoke")
    }

    func testOnlyWholeWordsChange() {
        XCTAssertEqual(WordReplacement.apply(rows, to: "The Zephyrines stayed"), "The Zephyrines stayed")
        XCTAssertEqual(WordReplacement.apply(rows, to: "A Zephyrineish mood"), "A Zephyrineish mood")
        XCTAssertEqual(WordReplacement.apply(rows, to: "Zephyrine9 stayed"), "Zephyrine9 stayed")
        XCTAssertEqual(WordReplacement.apply(rows, to: "9Zephyrine stayed"), "9Zephyrine stayed")
        XCTAssertEqual(WordReplacement.apply(rows, to: "éZephyrine stayed"), "éZephyrine stayed")
        XCTAssertEqual(WordReplacement.apply(rows, to: "Zephyrineé stayed"), "Zephyrineé stayed")
    }

    func testPunctuationAndThePossessiveAreKept() {
        XCTAssertEqual(WordReplacement.apply(rows, to: "Zephyrine's note"), "Quillmark's note")
        XCTAssertEqual(WordReplacement.apply(rows, to: "Ask Zephyrine, then."), "Ask Quillmark, then.")
        XCTAssertEqual(WordReplacement.apply(rows, to: "(Zephyrine)"), "(Quillmark)")
    }

    /// A text field can turn the typed apostrophe into a curly one while the
    /// service sends a straight one, or the other way round.
    func testStraightAndCurlyApostrophesMatchEachOther() {
        for (heard, text) in [("O'Zeph", "O’Zeph spoke"), ("O’Zeph", "O'Zeph spoke")] {
            let row = [WordReplacement(write: "Quillmark", heard: heard)]
            XCTAssertEqual(WordReplacement.apply(row, to: text), "Quillmark spoke")
        }
    }

    func testTheStartAndTheEndOfTheText() {
        XCTAssertEqual(WordReplacement.apply(rows, to: "Zephyrine spoke first"), "Quillmark spoke first")
        XCTAssertEqual(WordReplacement.apply(rows, to: "It was Zephyrine"), "It was Quillmark")
        XCTAssertEqual(WordReplacement.apply(rows, to: "Zephyrine"), "Quillmark")
    }

    func testAnyRunOfWhitespaceServesAsTheSpaceTypedInThePhrase() {
        let row = [WordReplacement(write: "Quillmark", heard: "Zephyrine Thistledown")]
        XCTAssertEqual(WordReplacement.apply(row, to: "Zephyrine Thistledown"), "Quillmark")
        XCTAssertEqual(WordReplacement.apply(row, to: "Zephyrine   Thistledown"), "Quillmark")
        XCTAssertEqual(WordReplacement.apply(row, to: "Zephyrine\nThistledown"), "Quillmark")
    }

    func testTheLongestPhraseWins() {
        let shortestFirst = [
            WordReplacement(write: "one word", heard: "Zephyrine"),
            WordReplacement(write: "two words", heard: "Zephyrine Thistledown"),
        ]
        XCTAssertEqual(WordReplacement.apply(shortestFirst, to: "Zephyrine Thistledown"), "two words")
        // The longer phrase is listed second and still wins, because the order
        // comes from the length of the phrase rather than from the list.
        XCTAssertEqual(
            WordReplacement.apply(shortestFirst.reversed(), to: "Zephyrine Thistledown"),
            "two words"
        )
    }

    /// Two rows can name the same phrase, and only one of them may write: the
    /// earlier row keeps it.
    func testTheEarlierRowWinsATie() {
        let tied = [
            WordReplacement(write: "first", heard: "Zephyrine"),
            WordReplacement(write: "second", heard: "Zephyrine"),
        ]
        XCTAssertEqual(WordReplacement.apply(tied, to: "Zephyrine spoke"), "first spoke")
    }

    func testOneRowsOutputIsNotCorrectedByAnotherRow() {
        let chain = [
            WordReplacement(write: "Zephyrine", heard: "Zafir"),
            WordReplacement(write: "Quillmark", heard: "Zephyrine"),
        ]
        XCTAssertEqual(WordReplacement.apply(chain, to: "Zafir spoke"), "Zephyrine spoke")
    }

    func testRegularExpressionCharactersInTheHeardPhraseAreLiteral() {
        let plus = [WordReplacement(write: "Quillmark", heard: "C++")]
        XCTAssertEqual(WordReplacement.apply(plus, to: "I write C++ daily"), "I write Quillmark daily")
        XCTAssertEqual(WordReplacement.apply(plus, to: "I write CCCC daily"), "I write CCCC daily")

        let dot = [WordReplacement(write: "Quillmark", heard: "a.b")]
        XCTAssertEqual(WordReplacement.apply(dot, to: "a.b is the phrase"), "Quillmark is the phrase")
        XCTAssertEqual(WordReplacement.apply(dot, to: "axb is not"), "axb is not")
    }

    func testDollarAndBackslashInTheWrittenWordArePlainCharacters() {
        let row = [WordReplacement(write: #"Quillmark $1 \ path"#, heard: "Zephyrine")]
        XCTAssertEqual(
            WordReplacement.apply(row, to: "Zephyrine spoke"),
            #"Quillmark $1 \ path"# + " spoke"
        )
    }

    func testBlankRowsAndStrayCommasAreIgnored() {
        let blankWrite = [WordReplacement(write: "", heard: "Zephyrine")]
        XCTAssertEqual(WordReplacement.apply(blankWrite, to: "Zephyrine spoke"), "Zephyrine spoke")

        let blankHeard = [WordReplacement(write: "Quillmark", heard: " , , ")]
        XCTAssertEqual(WordReplacement.apply(blankHeard, to: "Zephyrine spoke"), "Zephyrine spoke")

        let strayCommas = [
            WordReplacement(write: "", heard: "Zephyrine"),
            WordReplacement(write: "Quillmark", heard: ""),
            WordReplacement(write: "Quillmark", heard: " ,  Zephyrine , "),
        ]
        XCTAssertEqual(WordReplacement.apply(strayCommas, to: "Zephyrine spoke"), "Quillmark spoke")
    }

    func testAnEmptyListLeavesTheTextUnchanged() {
        XCTAssertEqual(WordReplacement.apply([], to: "Zephyrine spoke"), "Zephyrine spoke")
        XCTAssertEqual(WordReplacement.apply([], to: ""), "")
    }

    func testEmojiAroundTheMatchAreKept() {
        XCTAssertEqual(WordReplacement.apply(rows, to: "🎧 Zephyrine 🎧"), "🎧 Quillmark 🎧")
        XCTAssertEqual(WordReplacement.apply(rows, to: "🎧Zephyrine🎧"), "🎧Quillmark🎧")
    }

    func testAOneLetterPhraseDoesNotChangeTheTailOfAContraction() {
        let t = [WordReplacement(write: "Quillmark", heard: "t")]
        XCTAssertEqual(WordReplacement.apply(t, to: "don't"), "don't")
        XCTAssertEqual(WordReplacement.apply(t, to: "don’t"), "don’t")
        XCTAssertEqual(WordReplacement.apply(t, to: "t is a letter"), "Quillmark is a letter")

        let s = [WordReplacement(write: "Quillmark", heard: "s")]
        XCTAssertEqual(WordReplacement.apply(s, to: "it's"), "it's")
        XCTAssertEqual(WordReplacement.apply(s, to: "it’s"), "it’s")
        XCTAssertEqual(WordReplacement.apply(s, to: "s is a letter"), "Quillmark is a letter")
    }

    func testAPhraseBeforeAPossessiveStillChanges() {
        let row = [WordReplacement(write: "Anand", heard: "anand")]
        XCTAssertEqual(WordReplacement.apply(row, to: "anand's"), "Anand's")
        XCTAssertEqual(WordReplacement.apply(row, to: "anand’s"), "Anand’s")
    }

    func testAZeroWidthJoinerKeepsAnEmojiWhole() {
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let man = [WordReplacement(write: "Quillmark", heard: "\u{1F468}")]
        XCTAssertEqual(WordReplacement.apply(man, to: family), family)
        let woman = [WordReplacement(write: "Quillmark", heard: "\u{1F469}")]
        XCTAssertEqual(WordReplacement.apply(woman, to: family), family)
        XCTAssertEqual(WordReplacement.apply(man, to: "\u{1F468}"), "Quillmark")
    }

    func testAnNFDTypedPhraseMatchesPrecomposedText() {
        let row = [WordReplacement(write: "Quillmark", heard: "Cafe\u{0301}")]
        XCTAssertEqual(WordReplacement.apply(row, to: "Caf\u{00E9} spoke"), "Quillmark spoke")
        XCTAssertEqual(
            WordReplacement.apply(rows, to: "Cafe\u{0301} Zephyrine"),
            "Cafe\u{0301} Quillmark"
        )
    }

    /// A word after an apostrophe still changes when it is not the tail of an
    /// English contraction: an elided article or a shortened word is not a
    /// contraction.
    func testAWordAfterAnApostropheStillChangesWhenItIsNotAContractionTail() {
        let clock = [WordReplacement(write: "Clock", heard: "clock")]
        XCTAssertEqual(WordReplacement.apply(clock, to: "o'clock"), "o'Clock")

        let all = [WordReplacement(write: "All", heard: "all")]
        XCTAssertEqual(WordReplacement.apply(all, to: "y'all"), "y'All")

        let roll = [WordReplacement(write: "Roll", heard: "roll")]
        XCTAssertEqual(WordReplacement.apply(roll, to: "rock'n'roll"), "rock'n'Roll")

        let ai = [WordReplacement(write: "AI", heard: "IA")]
        XCTAssertEqual(WordReplacement.apply(ai, to: "l'IA"), "l'AI")

        let accord = [WordReplacement(write: "Accord", heard: "accord")]
        XCTAssertEqual(WordReplacement.apply(accord, to: "d'accord"), "d'Accord")
    }

    /// Every one or two letter English contraction tail is left alone after a
    /// straight or curly apostrophe, while a whole phrase before a possessive
    /// still changes.
    func testEveryContractionTailAfterBothApostrophesIsLeftAlone() {
        let tails: [(heard: String, straight: String, curly: String)] = [
            ("t", "don't", "don\u{2019}t"),
            ("s", "it's", "it\u{2019}s"),
            ("d", "I'd", "I\u{2019}d"),
            ("m", "I'm", "I\u{2019}m"),
            ("ll", "we'll", "we\u{2019}ll"),
            ("re", "they're", "they\u{2019}re"),
            ("ve", "I've", "I\u{2019}ve"),
        ]
        for (heard, straight, curly) in tails {
            let row = [WordReplacement(write: "Quillmark", heard: heard)]
            XCTAssertEqual(
                WordReplacement.apply(row, to: straight),
                straight,
                "\(heard) changed the tail of \(straight)"
            )
            XCTAssertEqual(
                WordReplacement.apply(row, to: curly),
                curly,
                "\(heard) changed the tail of \(curly)"
            )
        }

        let anand = [WordReplacement(write: "Anand", heard: "anand")]
        XCTAssertEqual(WordReplacement.apply(anand, to: "anand's"), "Anand's")
        XCTAssertEqual(WordReplacement.apply(anand, to: "anand\u{2019}s"), "Anand\u{2019}s")
    }
}

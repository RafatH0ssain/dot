import Foundation
import XCTest

@testable import DotCore

final class WordReplacementCacheTests: XCTestCase {
    private final class FailureLog: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []

        func append(_ item: String) {
            lock.lock()
            items.append(item)
            lock.unlock()
        }

        var all: [String] {
            lock.lock()
            defer { lock.unlock() }
            return items
        }
    }

    func testAlternatingListsEachUseTheirOwnCorrections() {
        let first = [WordReplacement(write: "Quillmark", heard: "Zephyrine")]
        let second = [WordReplacement(write: "Amberly", heard: "Zephyrine")]
        for _ in 0 ..< 4 {
            XCTAssertEqual(WordReplacement.apply(first, to: "Zephyrine spoke"), "Quillmark spoke")
            XCTAssertEqual(WordReplacement.apply(second, to: "Zephyrine spoke"), "Amberly spoke")
        }
    }

    func testSameValuesWithFreshIdsStillUseTheCachedPattern() {
        let original = [
            WordReplacement(write: "one", heard: "Zephyrine"),
            WordReplacement(write: "two", heard: "Zephyrine Thistledown"),
        ]
        let freshIds = [
            WordReplacement(write: "one", heard: "Zephyrine"),
            WordReplacement(write: "two", heard: "Zephyrine Thistledown"),
        ]
        XCTAssertNotEqual(original[0].id, freshIds[0].id)
        XCTAssertEqual(original, freshIds)
        XCTAssertEqual(
            WordReplacement.apply(original, to: "Zephyrine Thistledown"),
            "two"
        )
        XCTAssertEqual(
            WordReplacement.apply(freshIds, to: "Zephyrine Thistledown"),
            "two"
        )
        XCTAssertEqual(
            WordReplacement.apply(freshIds, to: "Zephyrine spoke"),
            "one spoke"
        )
    }

    func testReorderedRowsWinTiesAndLongPhrasesInTheirNewOrder() {
        let first = WordReplacement(write: "first", heard: "Zephyrine")
        let second = WordReplacement(write: "second", heard: "Zephyrine")
        XCTAssertEqual(
            WordReplacement.apply([first, second], to: "Zephyrine spoke"),
            "first spoke"
        )
        XCTAssertEqual(
            WordReplacement.apply([second, first], to: "Zephyrine spoke"),
            "second spoke"
        )
        XCTAssertEqual(
            WordReplacement.apply([first, second], to: "Zephyrine spoke"),
            "first spoke"
        )

        let short = WordReplacement(write: "short", heard: "Zephyrine")
        let long = WordReplacement(write: "long", heard: "Zephyrine Thistledown")
        XCTAssertEqual(
            WordReplacement.apply([short, long], to: "Zephyrine Thistledown"),
            "long"
        )
        XCTAssertEqual(
            WordReplacement.apply([long, short], to: "Zephyrine Thistledown"),
            "long"
        )
    }

    func testDuplicateRowsKeepTheEarlierWrite() {
        let rows = [
            WordReplacement(write: "first", heard: "Zephyrine"),
            WordReplacement(write: "first", heard: "Zephyrine"),
            WordReplacement(write: "second", heard: "Zephyrine"),
            WordReplacement(write: "long", heard: "Zephyrine Thistledown"),
        ]
        XCTAssertEqual(WordReplacement.apply(rows, to: "Zephyrine Thistledown"), "long")
        XCTAssertEqual(WordReplacement.apply(rows, to: "Zephyrine spoke"), "first spoke")
    }

    func testBlankAndUnusableListsLeaveTheTextAndTheCacheUsable() {
        let valid = [WordReplacement(write: "Quillmark", heard: "Zephyrine")]
        XCTAssertEqual(WordReplacement.apply(valid, to: "Zephyrine spoke"), "Quillmark spoke")

        let blankWrite = [WordReplacement(write: " ", heard: "Zephyrine")]
        let blankHeard = [WordReplacement(write: "Quillmark", heard: " , ")]
        let empty: [WordReplacement] = []
        XCTAssertEqual(WordReplacement.apply(blankWrite, to: "Zephyrine spoke"), "Zephyrine spoke")
        XCTAssertEqual(WordReplacement.apply(blankHeard, to: "Zephyrine spoke"), "Zephyrine spoke")
        XCTAssertEqual(WordReplacement.apply(empty, to: "Zephyrine spoke"), "Zephyrine spoke")
        XCTAssertEqual(WordReplacement.apply(blankWrite, to: "Zephyrine spoke"), "Zephyrine spoke")
        XCTAssertEqual(WordReplacement.apply(valid, to: "Zephyrine spoke"), "Quillmark spoke")
    }

    func testConcurrentAppliesWithDifferentListsStayCorrect() {
        let cases: [(rows: [WordReplacement], text: String, expected: String)] = [
            (
                [WordReplacement(write: "Quillmark", heard: "Zephyrine")],
                "Zephyrine spoke",
                "Quillmark spoke"
            ),
            (
                [WordReplacement(write: "Amberly", heard: "Thistledown")],
                "Thistledown spoke",
                "Amberly spoke"
            ),
            (
                [WordReplacement(write: "one", heard: "Zephyrine Thistledown")],
                "Zephyrine Thistledown",
                "one"
            ),
            (
                [WordReplacement(write: "", heard: "Zephyrine")],
                "Zephyrine spoke",
                "Zephyrine spoke"
            ),
        ]
        let failures = FailureLog()
        DispatchQueue.concurrentPerform(iterations: 200) { iteration in
            let entry = cases[iteration % cases.count]
            let actual = WordReplacement.apply(entry.rows, to: entry.text)
            if actual != entry.expected {
                failures.append("iteration \(iteration): \(actual) != \(entry.expected)")
            }
        }
        XCTAssertEqual(failures.all, [])
    }
}

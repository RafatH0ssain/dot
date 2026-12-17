import Foundation
import XCTest

@testable import DotCore

final class WordReplacementSettingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("dot-word-replacements-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func write(_ text: String, named name: String = "config.json") throws -> URL {
        let url = directory.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    func testTheDefaultIsAnEmptyList() {
        XCTAssertEqual(DotConfig.default.wordReplacements, [])
        XCTAssertEqual(DotConfig().wordReplacements, [])
    }

    func testAFileWithoutTheKeyLoadsAsAnEmptyList() throws {
        let url = try write(#"{"provider": "openai", "autoPaste": false}"#)
        let loaded = DotConfig.load(from: url)
        XCTAssertEqual(loaded.wordReplacements, [])
        XCTAssertFalse(loaded.autoPaste)
    }

    func testAValueOfTheWrongTypeKeepsTheOtherFields() throws {
        let url = try write(#"{"provider": "openai", "wordReplacements": "Quillmark"}"#)
        let loaded = DotConfig.load(from: url)
        XCTAssertEqual(loaded.wordReplacements, [])
        XCTAssertEqual(loaded.provider, "openai")
    }

    func testTheListSurvivesTheRoundTrip() throws {
        var config = DotConfig.default
        config.wordReplacements = [
            WordReplacement(write: "Quillmark", heard: "Zephyrine, Thistledown"),
            WordReplacement(write: "Zephyrine", heard: "zephyrine"),
        ]
        let url = directory.appendingPathComponent("word-replacements.json")
        try config.save(to: url)

        XCTAssertEqual(DotConfig.load(from: url).wordReplacements, config.wordReplacements)
    }

    /// One row of the wrong shape is dropped without taking the other rows or
    /// the rest of the file with it: a missing key, a number where a string
    /// belongs, and an element that is not a row object at all.
    func testOneMalformedRowKeepsTheOtherRows() throws {
        let url = try write("""
        {
          "provider": "groq",
          "wordReplacements": [
            {"write": "Quillmark"},
            {"write": 42, "heard": "Zephyrine"},
            7,
            "not a row",
            {"write": "Thistledown", "heard": "Zephy"}
          ]
        }
        """)
        let loaded = DotConfig.load(from: url, log: Log())
        XCTAssertEqual(loaded.provider, "groq")
        XCTAssertEqual(
            loaded.wordReplacements,
            [
                WordReplacement(write: "Quillmark", heard: ""),
                WordReplacement(write: "", heard: "Zephyrine"),
                WordReplacement(write: "Thistledown", heard: "Zephy"),
            ],
            "a malformed row took its neighbours or the settings around it"
        )
    }

    /// A list with no usable row keeps the settings around it.
    func testAListOfMalformedRowsLeavesTheOtherSettingsAlone() throws {
        let url = try write(#"{"provider": "groq", "wordReplacements": [7, "not a row", null]}"#)
        let loaded = DotConfig.load(from: url, log: Log())
        XCTAssertEqual(loaded.provider, "groq")
        XCTAssertEqual(loaded.wordReplacements, [])
    }

    /// Rows left empty on both sides are dropped when the file is read.
    func testBlankRowsAreDroppedOnLoad() throws {
        let url = try write("""
        {
          "wordReplacements": [
            {"write": "", "heard": ""},
            {"write": "  ", "heard": "\\n"},
            {"heard": "  "},
            {"write": "Quillmark", "heard": "Zephyrine"}
          ]
        }
        """)
        let loaded = DotConfig.load(from: url, log: Log())
        XCTAssertEqual(
            loaded.wordReplacements,
            [WordReplacement(write: "Quillmark", heard: "Zephyrine")]
        )
    }

    /// Saving keeps a row the person has just added and not typed in yet: the
    /// blank rows are dropped only when a file is read back.
    func testAnEmptyRowIsStillWrittenBySave() throws {
        var config = DotConfig.default
        config.wordReplacements = [
            WordReplacement(),
            WordReplacement(write: "Quillmark", heard: "Zephyrine"),
        ]
        let url = directory.appendingPathComponent("fresh-row.json")
        try config.save(to: url)

        let data = try Data(contentsOf: url)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [String: Any]
        )
        let rows = try XCTUnwrap(object["wordReplacements"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 2, "save dropped the row the person just added")
        XCTAssertEqual(rows.first?["write"] as? String, "")
        XCTAssertEqual(rows.first?["heard"] as? String, "")

        let loaded = DotConfig.load(from: url, log: Log())
        XCTAssertEqual(
            loaded.wordReplacements,
            [WordReplacement(write: "Quillmark", heard: "Zephyrine")]
        )
    }

    /// Dropped rows are recorded as their count and never as their content.
    func testDroppedRowsAreLoggedWithACountOnly() throws {
        let log = Log()
        let logURL = directory.appendingPathComponent("Dot.log")
        XCTAssertTrue(log.openFile(at: logURL))
        let url = try write("""
        {
          "wordReplacements": [
            {"write": "", "heard": ""},
            7,
            {"write": "Quillmark", "heard": "Zephyrine"}
          ]
        }
        """)
        let loaded = DotConfig.load(from: url, log: log)
        XCTAssertEqual(
            loaded.wordReplacements,
            [WordReplacement(write: "Quillmark", heard: "Zephyrine")]
        )

        log.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        let lines = text
            .split(separator: "\n")
            .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
            .filter { $0["event"] as? String == "config.word_replacements.dropped" }
        XCTAssertEqual(lines.count, 1, "the dropped rows were not logged once")
        let line = try XCTUnwrap(lines.first)
        XCTAssertEqual(line["count"] as? Int, 2)
        XCTAssertEqual(
            Set(line.keys),
            ["event", "level", "ts", "count"],
            "the drop line carried more than a count: \(line.keys.sorted())"
        )
        XCTAssertFalse(text.contains("Quillmark"), "the log held a correction's words")
        XCTAssertFalse(text.contains("Zephyrine"), "the log held a correction's words")
    }

    /// A file with every row intact logs no drop line.
    func testAnIntactListLogsNoDroppedRows() throws {
        let log = Log()
        let logURL = directory.appendingPathComponent("Dot.log")
        XCTAssertTrue(log.openFile(at: logURL))
        let url = try write(#"{"wordReplacements": [{"write": "Quillmark", "heard": "Zephyrine"}]}"#)
        _ = DotConfig.load(from: url, log: log)
        log.flush()
        let text = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertFalse(
            text.contains("config.word_replacements.dropped"),
            "an intact list claimed rows were dropped"
        )
    }

    /// A row's id is a handle for the list it is drawn in: fresh on every
    /// decode, absent from the file, and ignored when two rows are compared.
    func testRowIdentityIsFreshNotEncodedAndIgnoredByEquality() throws {
        let row = WordReplacement(write: "Quillmark", heard: "Zephyrine")
        let sameWords = WordReplacement(write: "Quillmark", heard: "Zephyrine")
        XCTAssertNotEqual(row.id, sameWords.id, "two rows were given the same id")
        XCTAssertEqual(row, sameWords, "equality compared the live row id")

        var edited = row
        edited.write = "Thistledown"
        XCTAssertEqual(edited.id, row.id, "editing a row changed its id")

        let encoded = try JSONEncoder().encode(row)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: encoded) as? [String: Any]
        )
        XCTAssertEqual(Set(object.keys), ["write", "heard"], "the row id was written to the file")

        let decoded = try JSONDecoder().decode(WordReplacement.self, from: encoded)
        XCTAssertNotEqual(decoded.id, row.id, "decoding a row reused its old id")
        XCTAssertEqual(decoded, row, "decoding changed the row's words")

        let url = try write("""
        {"wordReplacements": [{"write": "Quillmark", "heard": "Zephyrine"}]}
        """)
        let first = DotConfig.load(from: url, log: Log())
        let second = DotConfig.load(from: url, log: Log())
        XCTAssertEqual(first, second, "two loads of the same file compared unequal by row id")
        XCTAssertNotEqual(
            first.wordReplacements[0].id,
            second.wordReplacements[0].id,
            "two loads of the same file gave a row the same id"
        )
    }
}

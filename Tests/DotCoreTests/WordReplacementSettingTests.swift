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
}

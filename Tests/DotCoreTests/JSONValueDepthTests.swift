import XCTest

@testable import DotCore

/// How deeply JSON text may nest before the parser is asked to read it.
///
/// The scanner counts brackets outside strings and refuses anything past the
/// ceiling with the same `nil` an invalid document gets. `JSONSerialization`
/// refuses past the same depth on this system, so the parse tests state the
/// contract and the scanner tests below read the rule that enforces it.
final class JSONValueDepthTests: XCTestCase {
    private func nested(_ depth: Int) -> String {
        String(repeating: "[", count: depth) + "0" + String(repeating: "]", count: depth)
    }

    func testAJSONTextAtTheDepthCeilingIsRead() {
        XCTAssertNotNil(
            JSONValue.parse(nested(JSONValue.maximumNestingDepth)),
            "a document at the ceiling was refused"
        )
    }

    func testAJSONTextPastTheDepthCeilingIsRefused() {
        XCTAssertNil(
            JSONValue.parse(nested(JSONValue.maximumNestingDepth + 1)),
            "a document one bracket past the ceiling was read"
        )
    }

    func testNestingObjectsCountsTheSameWay() {
        let depth = JSONValue.maximumNestingDepth
        let accepted = String(repeating: #"{"a":"#, count: depth)
            + "1"
            + String(repeating: "}", count: depth)
        let refused = String(repeating: #"{"a":"#, count: depth + 1)
            + "1"
            + String(repeating: "}", count: depth + 1)
        XCTAssertNotNil(JSONValue.parse(accepted))
        XCTAssertNil(JSONValue.parse(refused))
    }

    func testABracketInsideAStringIsNotNesting() {
        let brackets = String(repeating: "[", count: 10_000)
        guard case .array(let items)? = JSONValue.parse("[\"\(brackets)\"]") else {
            return XCTFail("a bracket inside a string was counted as nesting")
        }
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.stringValue, brackets)
    }

    func testAnEscapedQuoteDoesNotEndTheString() {
        let brackets = String(repeating: "[", count: 10_000)
        // The text is ["\"[[[[..."] : an escaped quote, then the brackets, all
        // inside one string that closes with the quote before the final ].
        let text = "[\"\\\"" + brackets + "\"]"
        guard case .array(let items)? = JSONValue.parse(text) else {
            return XCTFail("an escaped quote was read as the end of the string")
        }
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.stringValue, "\"" + brackets)
    }

    func testAStringClosedAfterAnEscapedBackslashIsStructureAgain() {
        // \\ is a literal backslash and the quote after it ends the string, so
        // the array that follows is structure and is counted.
        let text = "[\"\\\\\"," + nested(JSONValue.maximumNestingDepth + 1) + "]"
        XCTAssertNil(JSONValue.parse(text), "brackets after a closed string were not counted")
    }

    // MARK: - The scanner itself

    /// The scanner is what the depth rule is: `JSONSerialization` on this
    /// system refuses past 512 as well, so the parse tests above would pass
    /// without it. These read the scanner directly.

    func testTheScannerAllowsTheCeilingAndRefusesTheNextBracket() {
        XCTAssertFalse(
            JSONValue.nestingExceeds(
                JSONValue.maximumNestingDepth,
                in: nested(JSONValue.maximumNestingDepth)
            )
        )
        XCTAssertTrue(
            JSONValue.nestingExceeds(
                JSONValue.maximumNestingDepth,
                in: nested(JSONValue.maximumNestingDepth + 1)
            )
        )
    }

    func testTheScannerIgnoresBracketsInsideStrings() {
        let brackets = String(repeating: "[", count: 10_000)
        XCTAssertFalse(JSONValue.nestingExceeds(JSONValue.maximumNestingDepth, in: "[\"\(brackets)\"]"))
    }

    func testTheScannerReadsAnEscapedQuoteAsPartOfTheString() {
        let brackets = String(repeating: "[", count: 10_000)
        let text = "[\"\\\"" + brackets + "\"]"
        XCTAssertFalse(JSONValue.nestingExceeds(JSONValue.maximumNestingDepth, in: text))
    }

    func testTheScannerCountsBracketsAfterAStringEndingInAnEscapedBackslash() {
        let text = "[\"\\\\\"," + nested(JSONValue.maximumNestingDepth + 1) + "]"
        XCTAssertTrue(JSONValue.nestingExceeds(JSONValue.maximumNestingDepth, in: text))
    }

    func testAClosingBracketBeforeOpeningOnesDoesNotHideTheDepth() {
        let text = "]" + nested(JSONValue.maximumNestingDepth + 1)
        XCTAssertTrue(JSONValue.nestingExceeds(JSONValue.maximumNestingDepth, in: text))
    }
}
